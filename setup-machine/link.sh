#!/bin/bash
# Links dotfiles/<package>/* into ~ with stow, one file at a time.
# A file already in ~ that isn't our link is moved to ~/.dotfiles-backup/<time>/
# first, so the repo's version wins and nothing is lost (no `stow --adopt`). A
# folder in ~ that links into an old checkout is backed up as a link, not
# reached through. If linking fails, everything backed up goes back.
#
#   ./link.sh            back up conflicts, then link
#   ./link.sh --dry-run  print what would happen, change nothing
set -euo pipefail
# shellcheck source=lib/common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
resolve_machine

DRY_RUN=0
[ "${1:-}" = --dry-run ] && DRY_RUN=1
BACKUP_DIR=""  # created on first conflict, unique per run

real() { (cd "$(dirname "$1")" 2>/dev/null && printf '%s/%s\n' "$(pwd -P)" "$(basename "$1")"); }
# Where a symlink points, as a physical path (empty if its directory is gone).
link_dest() {
  local dest
  dest="$(readlink "$1")"
  case "$dest" in /*) ;; *) dest="$(dirname "$1")/$dest" ;; esac
  real "$dest"
}

# A directory in ~ that is itself a link into the repo means stow "folded" it, and
# everything programs write there lands in the repo. Refuse rather than unstow it.
folded=""
for pkg in $STOW_PACKAGES; do
  for top in "$DOTFILES_DIR/$pkg"/.[!.]* "$DOTFILES_DIR/$pkg"/*; do
    [ -d "$top" ] || continue
    target="$HOME/$(basename "$top")"
    if [ -L "$target" ] && case "$(link_dest "$target")" in "$DOTFILES_DIR"/*) true ;; *) false ;; esac; then
      folded="$folded $target"
    fi
  done
done
if [ -n "$folded" ]; then
  echo "These directories are links into the repo (stow folded them):$folded" >&2
  echo "Run ./unfold.sh outside Claude Code first, then rerun this." >&2
  exit 1
fi

# Paths under ~ this run moved into BACKUP_DIR, newline-separated, so a failed
# stow can put them back.
moved=""
moved_count=0
backup() {
  local rel=$1
  if [ -z "$BACKUP_DIR" ]; then
    mkdir -p "$HOME/.dotfiles-backup"
    BACKUP_DIR="$(mktemp -d "$HOME/.dotfiles-backup/$(date +%Y%m%d-%H%M%S)-XXXX")"
  fi
  mkdir -p "$BACKUP_DIR/$(dirname "$rel")"
  mv "$HOME/$rel" "$BACKUP_DIR/$rel"
  moved="$rel
$moved"
  moved_count=$((moved_count + 1))
  echo "backed up: ~/$rel -> $BACKUP_DIR/$rel"
}

restore_backups() {
  local rel
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    if [ -e "$HOME/$rel" ] || [ -L "$HOME/$rel" ]; then
      echo "not restored, ~/$rel exists again: $BACKUP_DIR/$rel" >&2
      continue
    fi
    mkdir -p "$(dirname "$HOME/$rel")" && mv "$BACKUP_DIR/$rel" "$HOME/$rel" ||
      echo "could not restore ~/$rel from $BACKUP_DIR/$rel" >&2
  done <<< "$moved"
}

# Until stow has linked everything, any exit (a failed mv or stow, Ctrl-C) puts
# the backups back, so ~ is never left without its dotfiles.
linked=0
rollback_unless_linked() {
  [ "$linked" = 0 ] && [ "$moved_count" -gt 0 ] || return 0
  restore_backups
  find "$BACKUP_DIR" -depth -type d -empty -delete 2>/dev/null || true
  echo "Linking failed, so the $moved_count backed-up path(s) went back where they were." >&2
}
trap rollback_unless_linked EXIT

# The directory link closest to ~ among the parents of ~/<rel>, relative to ~.
linked_parent() {
  local dir found=""
  dir="$(dirname "$1")"
  while [ "$dir" != . ]; do
    [ -L "$HOME/$dir" ] && found="$dir"
    dir="$(dirname "$dir")"
  done
  printf '%s' "$found"
}

# Is ~/<parent> a link to the same folder in another checkout of this repo?
links_to_old_checkout() {
  local parent=$1 pkg=$2
  case "$(link_dest "$HOME/$parent")" in */dotfiles/"$pkg"/"$parent") return 0 ;; esac
  return 1
}

# A folder link to anywhere else is the user's own setup: stop before moving anything.
foreign=""
for pkg in $STOW_PACKAGES; do
  while IFS= read -r rel; do
    rel="${rel#./}"
    machine_skips "$rel" && continue
    parent="$(linked_parent "$rel")"
    [ -n "$parent" ] || continue
    links_to_old_checkout "$parent" "$pkg" && continue
    case "$foreign " in *" ~/$parent "*) ;; *) foreign="$foreign ~/$parent" ;; esac
  done < <(cd "$DOTFILES_DIR/$pkg" && find . \( -type f -o -type l \) ! -name .DS_Store)
done
if [ -n "$foreign" ]; then
  echo "These folders are links outside any dotfiles checkout, so stow can't link into them:$foreign" >&2
  echo "Replace each with a real folder, then rerun this." >&2
  exit 1
fi

conflicts=0
seen_parents=""
for pkg in $STOW_PACKAGES; do
  while IFS= read -r rel; do
    rel="${rel#./}"
    machine_skips "$rel" && continue
    # A folder link into an old checkout: the files behind it belong to that
    # checkout, and stow can't link through it. Back up the link itself.
    parent="$(linked_parent "$rel")"
    if [ -n "$parent" ]; then
      case "
$seen_parents
" in *"
$parent
"*) continue ;; esac
      seen_parents="$seen_parents
$parent"
      conflicts=$((conflicts + 1))
      if [ "$DRY_RUN" = 1 ]; then
        echo "would back up: ~/$parent (a directory link)"
      else
        backup "$parent"
      fi
      continue
    fi
    target="$HOME/$rel"
    source_file="$DOTFILES_DIR/$pkg/$rel"
    if [ -L "$target" ]; then
      [ "$(link_dest "$target")" = "$(real "$source_file")" ] && continue
    elif [ ! -e "$target" ]; then
      continue
    fi
    conflicts=$((conflicts + 1))
    if [ "$DRY_RUN" = 1 ]; then
      echo "would back up: ~/$rel"
    else
      backup "$rel"
    fi
  done < <(cd "$DOTFILES_DIR/$pkg" && find . \( -type f -o -type l \) ! -name .DS_Store)
done

ignore=()
case "$MACHINE" in personal) ignore=(--ignore='\.coveo$') ;; work) ignore=(--ignore='\.personal$') ;; esac
# shellcheck disable=SC2086
if [ "$DRY_RUN" = 1 ]; then
  echo "$conflicts file(s) would be backed up. Stow plan:"
  status=0
  plan="$(stow --no-folding --simulate --verbose=1 --dir="$DOTFILES_DIR" --target="$HOME" "${ignore[@]+"${ignore[@]}"}" $STOW_PACKAGES 2>&1)" || status=$?
  printf "%s\n" "$plan" | grep -v "^WARNING: in simulation mode" || true
  exit "$status"
else
  stow --no-folding --restow --dir="$DOTFILES_DIR" --target="$HOME" "${ignore[@]+"${ignore[@]}"}" $STOW_PACKAGES
  linked=1
  echo "Linked: $STOW_PACKAGES ($MACHINE)"
fi
