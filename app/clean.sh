#!/bin/zsh
# Safe project cleanup. Dry-run is the default; pass --execute to delete.

set -e
set -u
set -o pipefail

SCRIPT_DIR=${0:A:h}
MODE=dry-run

usage() {
  print "Usage: ./clean.sh [--dry-run | --execute]"
  print ""
  print "  --dry-run  Preview deletions and the post-clean project tree (default)."
  print "  --execute  Remove only files that Xcode/deploy.sh can regenerate."
}

case ${1:-"--dry-run"} in
  --dry-run) MODE=dry-run ;;
  --execute) MODE=execute ;;
  -h|--help) usage; exit 0 ;;
  *) print -u2 "Unknown option: $1"; usage >&2; exit 2 ;;
esac
[[ $# -le 1 ]] || { print -u2 "Only one option is accepted."; usage >&2; exit 2; }

# Keep this list deliberately narrow. Everything here is recreated by Xcode or
# deploy.sh. Reverse-engineering sources, diagnostics, photos, and documentation
# are intentionally excluded.
targets=(
  "$SCRIPT_DIR/build"
  "$SCRIPT_DIR/IRDongleLab.xcodeproj/xcuserdata"
  "$SCRIPT_DIR/IRDongleLab.xcodeproj/project.xcworkspace/xcuserdata"
  "$SCRIPT_DIR/.build"
  "$SCRIPT_DIR/.swiftpm"
)

print "Mode: $MODE"
print "Project: $SCRIPT_DIR"
print ""
print "Regenerable targets:"
found=0
for target in $targets; do
  # Refuse any future edit that accidentally points outside this project.
  [[ "$target" == "$SCRIPT_DIR"/* ]] || { print -u2 "Unsafe target: $target"; exit 3; }
  if [[ -e "$target" ]]; then
    found=1
    size=$(du -sh "$target" 2>/dev/null | awk '{print $1}')
    print "  $size  ${target#$SCRIPT_DIR/}"
  else
    print "  --    ${target#$SCRIPT_DIR/} (not present)"
  fi
done

print ""
if [[ $MODE == execute ]]; then
  for target in $targets; do
    [[ -e "$target" ]] && rm -rf -- "$target"
  done
  # Finder metadata is disposable, but remove only files beneath this project.
  find "$SCRIPT_DIR" -type f -name .DS_Store -delete
  print "Cleanup complete. Run ./deploy.sh to regenerate the build directory."
else
  [[ $found -eq 1 ]] && print "No files were deleted. Re-run with --execute to clean." || print "Nothing currently needs cleaning."
fi

print ""
print "Project tree after cleanup${MODE/dry-run/ (simulated)}:"
if command -v tree >/dev/null 2>&1; then
  if [[ $MODE == dry-run ]]; then
    tree -a -I '.git|build|xcuserdata|.build|.swiftpm|.DS_Store' "$SCRIPT_DIR"
  else
    tree -a -I '.git|.DS_Store' "$SCRIPT_DIR"
  fi
else
  # Portable tree-like view available on a stock macOS installation.
  find "$SCRIPT_DIR" \
    \( -name .git -o -name build -o -name xcuserdata -o -name .build -o -name .swiftpm \) -prune -o \
    -name .DS_Store -prune -o -print | \
    sed "s|^$SCRIPT_DIR|.|" | sort
fi
