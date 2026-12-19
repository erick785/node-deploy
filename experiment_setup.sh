#!/usr/bin/env bash

prepare_python_env() {
    local env_dir="$SCRIPT_DIR/genesis/.venv"
    local requirements="$SCRIPT_DIR/requirements.txt"
    local marker="$env_dir/.requirements.sha256"
    local requirements_hash

    if [[ ! -x "$env_dir/bin/python" ]]; then
        python3 -m venv "$env_dir"
    fi
    requirements_hash=$(sha256sum "$requirements" | awk '{print $1}')
    if [[ ! -f "$marker" || $(<"$marker") != "$requirements_hash" ]]; then
        "$env_dir/bin/pip" install -r "$requirements"
        printf '%s\n' "$requirements_hash" > "$marker"
    fi
}

prepare_go_path() {
    local candidate
    command -v go >/dev/null 2>&1 && return 0
    for candidate in /usr/local/go/bin/go /usr/lib/go-*/bin/go; do
        if [[ -x "$candidate" ]]; then
            export PATH="$(dirname "$candidate"):$PATH"
            return 0
        fi
    done
    echo "Go is not installed. Run ./setup_dev.sh first." >&2
    return 1
}

checkout_source_branch() {
    local source_dir=$1
    local branch=$2

    if git -C "$source_dir" show-ref --verify --quiet "refs/heads/$branch"; then
        git -C "$source_dir" switch "$branch"
    elif git -C "$source_dir" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
        git -C "$source_dir" switch --track -c "$branch" "origin/$branch"
    else
        git -C "$source_dir" fetch origin "$branch"
        git -C "$source_dir" switch --track -c "$branch" "origin/$branch"
    fi
}

build_bsc_binaries() {
    local source_dir=$1
    local source_commit marker="$SCRIPT_DIR/bin/.bsc-source-commit"
    source_commit=$(git -C "$source_dir" rev-parse HEAD)
    if [[ -x "$SCRIPT_DIR/bin/geth" && -x "$SCRIPT_DIR/bin/bootnode" \
        && -f "$marker" && $(<"$marker") == "$source_commit" ]]; then
        return 0
    fi
    mkdir -p "$SCRIPT_DIR/bin"
    (cd "$source_dir" && go build -o "$SCRIPT_DIR/bin/geth" ./cmd/geth)
    (cd "$source_dir" && go build -o "$SCRIPT_DIR/bin/bootnode" ./cmd/bootnode)
    printf '%s\n' "$source_commit" > "$marker"
}
