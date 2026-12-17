# List available recipes (default when running bare `just`).
default:
    @just --list

# Stamp next -hkN version, commit, tag, and push to trigger Release CI ([version] [--dry-run]).
release *args:
    ./scripts/release.sh {{args}}

# Wait for Release CI, promote [tag] off pre-release to Latest, and refresh shll.ai/versions.json ([tag] [--no-refresh]).
promote *args:
    ./scripts/promote.sh {{args}}
