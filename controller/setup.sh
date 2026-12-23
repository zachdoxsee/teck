#!/bin/bash
# Creates controller/noca (NOCA at a pinned commit, with patches/ applied) and
# controller/venv (a standalone Python 3.12 with the packages in
# requirements.lock, and in requirements-tests.lock with --with-tests).
# lock.py says how to regenerate both lock files.
#
# Safe to run again: it replaces only what an earlier run created, and puts the
# earlier copies back if anything fails. It refuses to replace a controller/noca
# with changes in it, but controller/venv is replaced whole, including anything
# added to it. controller/venv/.tecc-ready exists only after a complete run.
set -euo pipefail

noca_url="https://github.com/NVIDIA/NOCA.git"
noca_commit="0807956d52a0da2664259973ceb5d1e9122dd00f"

# The SHA-256 is the one published in the release's SHA256SUMS.
python_url="https://github.com/astral-sh/python-build-standalone/releases/download/20261215/cpython-3.12.16%2B20261215-aarch64-apple-darwin-install_only_stripped.tar.gz"
python_sha256="608715a9847420a9928bdf8d2fb8138b85fdd688880a5f957c25513160597255"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
noca="$here/noca"
venv="$here/venv"
noca_marker="$noca/.git/tecc-setup"
venv_marker="$venv/.tecc-setup"

fail() {
    echo "setup.sh: $*" >&2
    exit 1
}

with_tests=false
case "$*" in
    "") ;;
    --with-tests) with_tests=true ;;
    *) fail "usage: setup.sh [--with-tests]" ;;
esac

[ "$(uname -sm)" = "Darwin arm64" ] || fail "this needs a Mac with Apple silicon"

# git-lfs is not needed, so a global LFS filter must not run. Neither must hooks.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export GIT_LFS_SKIP_SMUDGE=1
checkout_git() {
    git -C "$1" -c core.hooksPath=/dev/null -c core.autocrlf=false \
        -c filter.lfs.smudge= -c filter.lfs.clean= -c filter.lfs.process= \
        -c filter.lfs.required=false "${@:2}"
}

# The tree that a checkout's files would make, without touching its own index.
files_tree() {
    rm -f "$work/index"
    GIT_INDEX_FILE="$work/index" checkout_git "$1" read-tree HEAD &&
        GIT_INDEX_FILE="$work/index" checkout_git "$1" add -A &&
        GIT_INDEX_FILE="$work/index" checkout_git "$1" write-tree
}

check_noca_is_unedited() {
    local edited="controller/noca has changes that setup.sh did not make; move them out first"
    local ignored
    [ ! -L "$noca" ] && [ -f "$noca_marker" ] ||
        fail "controller/noca was not created by setup.sh; move it away first"
    [ "$(checkout_git "$noca" rev-parse HEAD) $(files_tree "$noca")" = "$(cat "$noca_marker")" ] ||
        fail "$edited"
    [ -z "$(checkout_git "$noca" for-each-ref refs/heads refs/stash)" ] || fail "$edited"
    ignored="$(checkout_git "$noca" ls-files --others --ignored --exclude-standard)"
    ignored="$(grep -vE '(^|/)(__pycache__|\.pytest_cache|\.hypothesis)/|(^|/)\.DS_Store$' <<<"$ignored" || true)"
    [ -z "$ignored" ] || fail "$edited"
}

work="$(mktemp -d "$here/.setup.XXXXXX")"
mkdir "$work/new" "$work/old"
replacing=false

# Puts the earlier copies back unless the run finished, then removes $work.
# $work stays if an earlier copy could not be put back, because it is in there.
finish() {
    local status=$? name kept=false
    trap '' HUP INT TERM
    trap - EXIT
    if $replacing; then
        for name in noca venv; do
            # What this run put in place has left $work/new.
            [ -e "$work/new/$name" ] || rm -rf "${here:?}/$name" || true
            [ -e "$work/old/$name" ] || continue
            if [ -e "$here/$name" ] || ! mv "$work/old/$name" "$here/$name"; then
                kept=true
            fi
        done
    fi
    if $kept; then
        echo "setup.sh: could not put the earlier copy back; it is in $work/old" >&2
    else
        rm -rf "$work"
    fi
    exit "$status"
}
trap finish EXIT
trap 'exit 1' HUP INT TERM

check_replaceable() {
    if [ -e "$noca" ] || [ -L "$noca" ]; then
        check_noca_is_unedited
    fi
    if [ -e "$venv" ] || [ -L "$venv" ]; then
        [ ! -L "$venv" ] && [ -f "$venv_marker" ] ||
            fail "controller/venv was not created by setup.sh; move it away first"
    fi
}
check_replaceable

echo "Getting NOCA $noca_commit"
mkdir "$work/new/noca"
checkout_git "$work/new/noca" init --quiet
for setting in smudge clean process; do
    git -C "$work/new/noca" config "filter.lfs.$setting" ""
done
git -C "$work/new/noca" config filter.lfs.required false
checkout_git "$work/new/noca" remote add origin "$noca_url"
checkout_git "$work/new/noca" fetch --quiet --depth 1 origin "$noca_commit"
checkout_git "$work/new/noca" checkout --quiet --detach "$noca_commit"
for patch in "$here"/patches/*.patch; do
    echo "Applying $(basename "$patch")"
    checkout_git "$work/new/noca" apply "$patch"
done
tree="$(files_tree "$work/new/noca")"
echo "$noca_commit $tree" > "$work/new/noca/.git/tecc-setup"

echo "Getting Python 3.12"
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --output "$work/python.tar.gz" "$python_url"
echo "$python_sha256  $work/python.tar.gz" | shasum -a 256 --check --status ||
    fail "the Python download does not match its SHA-256"
mkdir "$work/new/venv"
tar -xzf "$work/python.tar.gz" -C "$work/new/venv" --strip-components 1
touch "$work/new/venv/.tecc-setup"

"$work/new/venv/bin/python3.12" -I "$here/lock.py" check \
    "$work/new/noca/controllers/computer_controller/requirements.txt" ||
    fail "requirements.lock does not match NOCA's requirements"

# The downloads took a while, so look again before replacing anything.
check_replaceable
replacing=true
for name in noca venv; do
    if [ -e "$here/$name" ]; then
        mv "$here/$name" "$work/old/$name"
    fi
    mv "$work/new/$name" "$here/$name"
done

echo "Installing the locked packages"
locks=(-r "$here/requirements.lock")
if $with_tests; then
    locks+=(-r "$here/requirements-tests.lock")
fi
# Pip runs from its final place, because it writes that path into its scripts.
# --isolated ignores PIP_* variables, and PIP_CONFIG_FILE all configuration files.
venv_pip() {
    TMPDIR="$work" PIP_CONFIG_FILE=/dev/null "$venv/bin/python3.12" -I -m pip \
        --isolated --disable-pip-version-check --no-cache-dir "$@"
}
venv_pip install --quiet --require-hashes --no-deps --only-binary :all: \
    --index-url https://pypi.org/simple "${locks[@]}"
venv_pip check > /dev/null || fail "the locked packages do not fit together"

touch "$venv/.tecc-ready"
replacing=false
echo "The controller is ready in $here"
