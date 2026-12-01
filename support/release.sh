#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# Release a cappysan asustor package: checks, bump, push, build, sign, upload,
# and GitLab release.
#
# Usage: support/release.sh [options] VERSION
#
#   VERSION          new version, passed to "git bump" (e.g.: 5.2.2-r110)
#
#   -n, --dry-run    print the commands instead of running them, except the
#                    pre-commit check which is run
#   -h, --help       show this help
#
# Settings are read from the [tool.release] section of pyproject.toml:
#   keyid            GPG key used to sign the APK
#   remote           upload host, e.g.: example.com (as root)
#   remotedir        upload directory on the remote host
#   folder           download folder, in remotedir
#   downloads_url    public URL of remotedir, e.g.: https://example.com/downloads
#   wordpress_url    WordPress site with the package pages, e.g.: https://example.com
#
# GITLAB_TOKEN, used by glab, is read from ~/.python-gitlab.cfg when not set:
# the private_token of the section named by "default" in [global].
#
# The version is read from pyproject.toml and must match apk/CONTROL/config.json.
# Once they match, .answers.yml is updated to that version. The git tag and the
# APK file name must match it too.
set -euo pipefail

DRY_RUN=0
NEW_VERSION=""

# --- Helpers ------------------------------------------------------------------
die()  { echo "release: error: $*" >&2; exit 1; }
info() { echo; echo "==> $*"; }
run()  {
  echo "+ $*"
  if test "${DRY_RUN}" -eq 0; then "$@"; fi
}
usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }

# Read a value from pyproject.toml, e.g.: toml tool.release.keyid
toml() {
  python3 -c '
import sys, tomllib
value = tomllib.load(open("pyproject.toml", "rb"))
for key in sys.argv[1].split("."):
    value = value.get(key, {}) if isinstance(value, dict) else {}
print(value if isinstance(value, str) else "")
' "$1"
}

version_pyproject() { toml project.version; }
version_bump()      { toml tool.bumpversion.current_version; }
version_control()   { python3 -c 'import json; print(json.load(open("apk/CONTROL/config.json"))["general"]["version"])'; }
version_answers()   { sed -n 's/^ *- version: *"\(.*\)"/\1/p' .answers.yml | head -1; }
package_name()      { python3 -c 'import json; print(json.load(open("apk/CONTROL/config.json"))["general"]["package"])'; }
package_arch()      { python3 -c 'import json; print(json.load(open("apk/CONTROL/config.json"))["general"]["architecture"])'; }
# private_token of the default section of ~/.python-gitlab.cfg
gitlab_token() {
  python3 -c '
import configparser, os
cfg = configparser.ConfigParser(interpolation=None)
cfg.read(os.path.expanduser("~/.python-gitlab.cfg"))
section = cfg.get("global", "default", fallback="")
print(cfg.get(section, "private_token", fallback="") if section else "")
'
}
# WordPress post id of the package page, looked up by slug (empty if not found)
wordpress_post_id() {
  python3 -c '
import json, sys, urllib.request
url = sys.argv[1] + "/wp-json/wp/v2/posts?slug=" + sys.argv[2] + "&_fields=id"
try:
    with urllib.request.urlopen(url, timeout=10) as r:
        posts = json.load(r)
    print(posts[0]["id"] if posts else "")
except Exception:
    print("")
' "${WORDPRESS_URL}" "$1"
}


# The version of the package, from pyproject.toml
version()  { version_pyproject; }
apk_file() { echo "$(package_name)_$(version)_$(package_arch).apk"; }

# pyproject.toml must match apk/CONTROL/config.json
check_versions() {
  local pyproject control bump
  pyproject=$(version_pyproject)
  bump=$(version_bump)
  control=$(version_control)
  test -n "${pyproject}" || die "no version in pyproject.toml"
  test "${bump}" = "${pyproject}" \
    || die "pyproject.toml: current_version '${bump}' differs from version '${pyproject}'"
  test "${control}" = "${pyproject}" \
    || die "apk/CONTROL/config.json has '${control}', pyproject.toml has '${pyproject}'"
  echo "  version: ${pyproject} (pyproject.toml and apk/CONTROL/config.json agree)"
}

# Set the version of .answers.yml to the one of pyproject.toml
sync_answers() {
  local version
  version=$(version)
  if test "$(version_answers)" = "${version}"; then
    echo "  .answers.yml: ${version}"
    return 0
  fi
  echo "  .answers.yml: $(version_answers) -> ${version}"
  run sed -i "s/^\( *- version: *\)\".*\"/\1\"${version}\"/" .answers.yml
}

# --- Steps --------------------------------------------------------------------
step_check() {
  local tool
  info "Checking repository, tools, and versions"
  test -f apk/CONTROL/config.json || die "run from the package root (apk/CONTROL/config.json not found)"
  test -n "${NEW_VERSION}" || die "no VERSION given (e.g.: $0 5.2.2-r110)"

  for tool in git python3 make gpg rsync ssh pre-commit glab; do
    command -v "${tool}" >/dev/null || die "missing tool: ${tool}"
  done

  test -n "${KEYID}"     || die "no keyid in [tool.release] of pyproject.toml"
  test -n "${REMOTE}"    || die "no remote in [tool.release] of pyproject.toml"
  test -n "${REMOTEDIR}" || die "no remotedir in [tool.release] of pyproject.toml"
  test -n "${FOLDER}"    || die "no folder in [tool.release] of pyproject.toml"
  test -n "${DOWNLOADS_URL}" || die "no downloads_url in [tool.release] of pyproject.toml"
  test -n "${WORDPRESS_URL}" || die "no wordpress_url in [tool.release] of pyproject.toml"

  test -n "${GITLAB_TOKEN:-}" || die "no GITLAB_TOKEN, and no private_token in ~/.python-gitlab.cfg"
  # Read-only call: fails if the token is invalid or expired
  glab api user >/dev/null || die "GITLAB_TOKEN is not valid (glab api user failed)"
  echo "  gitlab token: valid"

  git remote | grep -qx github || die "no 'github' git remote"
  echo "  github remote: $(git remote get-url github)"

  # Signing a test message checks the key, and asks for its passphrase if
  # it is locked: gpg-agent then keeps it unlocked for the signing step.
  echo "release check" | gpg --local-user "${KEYID}" --armor --sign --output /dev/null \
    || die "cannot sign with GPG key ${KEYID}"
  echo "  gpg key: ${KEYID} unlocked"

  ssh -o BatchMode=yes -o ConnectTimeout=10 "root@${REMOTE}" true || die "cannot connect to root@${REMOTE} with ssh"
  echo "  ssh: root@${REMOTE} reachable"

  check_versions
}

# Update pre-commit, run it, and set the .answers.yml version: all changes go
# in a single "Prepare for release" commit. Untracked files are ignored.
step_precommit() {
  info "Preparing release"
  run pre-commit autoupdate
  # pre-commit fails when its hooks modify files: run it again to check the
  # modified files pass. Also run during a dry run: it is the check of the release.
  echo "+ make pc"
  make pc || { echo "  pre-commit modified files, running it again"; make pc; } \
    || die "pre-commit fails"
  sync_answers
  if test -n "$(git status --porcelain --untracked-files=no)"; then
    run git add --update
    run git commit -m "Prepare for release"
  else
    echo "  nothing to commit"
  fi
}

step_bump() {
  info "Bumping version to ${NEW_VERSION}"
  if test -n "$(git status --porcelain --untracked-files=no)"; then
    if test "${DRY_RUN}" -eq 0; then die "working tree is not clean"; fi
    echo "  (dry run) working tree is not clean"
  fi
  run git bump "${NEW_VERSION}"
  test "${DRY_RUN}" -eq 1 && return 0
  check_versions
  test "$(version)" = "${NEW_VERSION}" \
    || die "pyproject.toml has $(version) after the bump, expected ${NEW_VERSION}"
  test "$(version_answers)" = "${NEW_VERSION}" \
    || die ".answers.yml has $(version_answers) after the bump, expected ${NEW_VERSION}"
  git rev-parse -q --verify "refs/tags/$(version)" >/dev/null \
    || die "tag $(version) was not created"
}

step_push() {
  info "Pushing $(version)"
  run git push
  run git push --tags
  run git push github
  run git push github --tags
}

step_build() {
  info "Building APK"
  run rm -f ./*.apk ./*.apk.sig
  run make apk
  test "${DRY_RUN}" -eq 1 && return 0
  test -f "$(apk_file)" || die "expected $(apk_file), found: $(ls ./*.apk 2>/dev/null || echo nothing)"
  echo "  built: $(apk_file)"
}

step_sign() {
  info "Signing APK"
  run gpg --local-user "${KEYID}" --armor --detach-sign --yes --output "$(apk_file).sig" "$(apk_file)"
  test "${DRY_RUN}" -eq 1 && return 0
  gpg --verify "$(apk_file).sig" "$(apk_file)"
}

step_upload() {
  local apk
  apk=$(apk_file)
  info "Uploading to root@${REMOTE}:${REMOTEDIR}/${FOLDER}/"
  test -f "${apk}" -a -f "${apk}.sig" || test "${DRY_RUN}" -eq 1 || die "${apk} or its signature is missing"
  run rsync -av "${apk}" "${apk}.sig" "root@${REMOTE}:${REMOTEDIR}/${FOLDER}/"
  # Check the existing checksums, then regenerate them with the new files
  run ssh -o BatchMode=yes "root@${REMOTE}" "cd '${REMOTEDIR}/${FOLDER}' && \
    { test ! -f MD5SUMS || md5sum --check < MD5SUMS; } && md5sum *.apk *.apk.sig > MD5SUMS && \
    { test ! -f SHA512SUMS || sha512sum --check < SHA512SUMS; } && sha512sum *.apk *.apk.sig > SHA512SUMS"
  # One-line file read by the packages to tell that an update is available
  run ssh -o BatchMode=yes "root@${REMOTE}" "cd '${REMOTEDIR}/${FOLDER}' && echo '$(version)' > LATEST"
  echo "  view: ${DOWNLOADS_URL}/${FOLDER}/"
  echo "  latest: ${DOWNLOADS_URL}/${FOLDER}/LATEST"
}

step_release() {
  local version apk
  version=$(version)
  apk=$(apk_file)
  info "Releases"
  # glab uses the GitLab project of the "origin" remote
  run glab release create "${version}" \
    --name "${version}" --notes-file CHANGELOG.md \
    --assets-links "[{\"name\":\"Download\",\"url\":\"${DOWNLOADS_URL}/${FOLDER}/${apk}\",\"link_type\":\"package\"},{\"name\":\"Signature\",\"url\":\"${DOWNLOADS_URL}/${FOLDER}/${apk}.sig\",\"link_type\":\"other\"}]"
}

# The WordPress page can't be updated through its API: print its edit link
step_wordpress() {
  local post_id
  info "WordPress"
  post_id=$(wordpress_post_id "${FOLDER}")
  if test -n "${post_id}"; then
    echo "  Update the version to $(version) on the package page:"
    echo "    ${WORDPRESS_URL}/wp-admin/post.php?post=${post_id}&action=edit"
  else
    echo "  No WordPress post with slug '${FOLDER}': update the version on the package page:"
    echo "    ${WORDPRESS_URL}/wp-admin/edit.php?s=${FOLDER}"
  fi
}

# --- Main ---------------------------------------------------------------------
OPTIONS=$(getopt --options nh --longoptions dry-run,help --name release -- "$@") || { usage >&2; exit 2; }
eval set -- "${OPTIONS}"
while true; do
  case "$1" in
    -n|--dry-run) DRY_RUN=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    --)           shift; break ;;
    *)            die "unexpected option: $1" ;;
  esac
done
test $# -le 1 || die "only one VERSION expected"
NEW_VERSION=${1:-}

test -f pyproject.toml || die "run from the package root (pyproject.toml not found)"
KEYID=$(toml tool.release.keyid)
REMOTE=$(toml tool.release.remote)
REMOTEDIR=$(toml tool.release.remotedir)
FOLDER=$(toml tool.release.folder)
DOWNLOADS_URL=$(toml tool.release.downloads_url)
WORDPRESS_URL=$(toml tool.release.wordpress_url)
if test -z "${GITLAB_TOKEN:-}"; then
  GITLAB_TOKEN=$(gitlab_token)
fi
export GITLAB_TOKEN

step_check
step_precommit
step_bump
step_push
step_build
step_sign
step_upload
step_release

info "Done: $(version)"

step_wordpress
echo "  Date: " $(date)
echo
