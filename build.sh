#!/bin/bash
set -eo pipefail

if [ ! -f /workspace/config ]; then
  echo "Missing /workspace/config"
  exit 1
fi
. /workspace/config

COMMITTER_NAME=${COMMITTER_NAME:?"COMMITTER_NAME is not set"}
COMMITTER_EMAIL=${COMMITTER_EMAIL:?"COMITTER_EMAIL is not set"}
RELEASE_DATE=${RELEASE_DATE:-`date +%Y-%m-%d -d 'thursday'`}
RELEASE_BRANCH=${RELEASE_BRANCH:?"RELEASE_BRANCH is not set"}
RELEASE_VERSION=${RELEASE_VERSION:?"RELEASE_VERSION is not set"}
GPG_KEY=${GPG_KEY:?"GPG_KEY is not set"}
CONFIGURE_AC=${CONFIGURE_AC:-"configure.ac"}
MAKE_JOBS=${MAKE_JOBS:-`nproc`}
TEST_JOBS=${TEST_JOBS:-`nproc`}
UPMERGE_TO_MASTER=${UPMERGE_TO_MASTER:-no}
case "$UPMERGE_TO_MASTER" in
  yes|no) ;;
  *) echo "UPMERGE_TO_MASTER must be yes or no" >&2; exit 1 ;;
esac

CLONE_FROM_STAGING=${CLONE_FROM_STAGING:-no}
case "$CLONE_FROM_STAGING" in
  yes|no) ;;
  *) echo "CLONE_FROM_STAGING must be yes or no" >&2; exit 1 ;;
esac

PHP_REPO_PUSH=${PHP_REPO_PUSH:-"git@github.com:php/php-src"}

# Translate version
RELEASE_VERSION_ORIGINAL=$RELEASE_VERSION
CONFIGURED_ZEND_VERSION=${ZEND_VERSION:-}
. /parse-version.sh "$RELEASE_VERSION"
POINT_RELEASE_BRANCH="PHP-${VERSION_MAJOR}.${VERSION_MINOR}"
RC_RELEASE_BRANCH="${POINT_RELEASE_BRANCH}.${VERSION_PATCH}"
FINAL_NEWS_DATE=
if [ "$RELEASE_BRANCH" = "$POINT_RELEASE_BRANCH" ] && \
   [ "$CUT_RELEASE_BRANCH" = "$RC_RELEASE_BRANCH" ]; then
  if [ -z "$STABLE_RELEASE_DATE" ]; then
    RC_DATE=$(date -d "$RELEASE_DATE" +%F)
    RC_WEEKDAY=$(date -d "$RC_DATE" +%u)
    STABLE_RELEASE_DATE=$(date -d "$RC_DATE +$((14 + 4 - RC_WEEKDAY)) days" +%F)
  fi
  FINAL_NEWS_DATE=$(date -d "$STABLE_RELEASE_DATE" '+%d %b %Y')
fi
PHP_REPO_STAGING=${PHP_REPO_STAGING:-"git@github.com:php/php-src-staging.git"}
PHP_REPO_FETCH=${PHP_REPO_FETCH:-"https://github.com/php/php-src"}

# Prepare GPG stuff
if [ ! -d /tmp/gnupg ]; then
  echo Please bind mount your .gnupg folder to  /tmp/gnupg
  exit 1
fi

mkdir -p /root/.gnupg
chmod 700 /root/.gnupg
cp -Rp /tmp/gnupg/* /root/.gnupg/

# Force TTY pinentry
cat > /root/.gnupg/gpg-agent.conf <<EOF
default-cache-ttl 1800
max-cache-ttl 7200
pinentry-program /usr/bin/pinentry-curses
EOF

# Reveal our plan
echo "php-release builder"
echo "-------------------"
echo "COMMITTER_NAME=${COMMITTER_NAME}"
echo "COMMITTER_EMAIL=${COMMITTER_EMAIL}"
echo "GPG_KEY=${GPG_KEY}"
echo "RELEASE_DATE=${RELEASE_DATE}"
if [ -n "$FINAL_NEWS_DATE" ]; then
  echo "STABLE_RELEASE_DATE=${STABLE_RELEASE_DATE}"
fi
echo -n "RELEASE_BRANCH="
if [  -z "$CUT_RELEASE_BRANCH" ]; then
  echo "$RELEASE_BRANCH"
else
  echo "$CUT_RELEASE_BRANCH (new branch cut from $RELEASE_BRANCH)"
fi
echo "RELEASE_VERSION=${RELEASE_VERSION}"
echo "CLONE_FROM_STAGING=${CLONE_FROM_STAGING}"
echo "-------------------"

# Clean up workspace
cd /workspace
rm -rf php-src
rm -f  log/{config,make,tests}.{debug-,}[nz]ts.log

# Clone from source (using public readable),
# Configure commiter,
# then update branch to push destination
CLONE_REPO=$PHP_REPO_FETCH
if [ "$CLONE_FROM_STAGING" = yes ]; then
  CLONE_REPO=$PHP_REPO_STAGING
fi
echo "Cloning from ${CLONE_REPO}"
cd /workspace

CLONE_OPTIONS=()
if [ "${UPMERGE_TO_MASTER:-no}" = no ]; then
  CLONE_OPTIONS+=(--depth="${CLONE_DEPTH:-100}")
fi
git clone -b "$RELEASE_BRANCH" -o upstream --single-branch "${CLONE_OPTIONS[@]}" "${CLONE_REPO:-$PHP_REPO_FETCH}" php-src

cd /workspace/php-src

if [ "${CLONE_FROM_STAGING:-no}" = yes ]; then
  git remote set-url upstream "$PHP_REPO_FETCH"
  git fetch "${CLONE_OPTIONS[@]}" upstream "+refs/heads/${RELEASE_BRANCH}:refs/remotes/upstream/${RELEASE_BRANCH}"
fi

# Discover version branches rather than assuming which version master contains.
UPMERGE_BRANCHES=
if [ "${UPMERGE_TO_MASTER:-no}" = yes ] && [ "$RELEASE_BRANCH" != master ]; then
  if [[ ! "$RELEASE_BRANCH" =~ ^PHP-([0-9]+)\.([0-9]+)(\.[0-9]+)?$ ]]; then
    echo "Cannot determine upmerge sequence for $RELEASE_BRANCH" >&2
    exit 1
  fi
  UPMERGE_MAJOR=${BASH_REMATCH[1]}
  UPMERGE_MINOR=${BASH_REMATCH[2]}
  UPMERGE_BRANCHES=$(git ls-remote --heads upstream | \
    sed -n 's@.*refs/heads/\(PHP-[0-9]\+\.[0-9]\+\)$@\1@p' | \
    sort -V | awk -F '[-.]' -v major="$UPMERGE_MAJOR" -v minor="$UPMERGE_MINOR" -v source="$RELEASE_BRANCH" \
      '$2 > major || ($2 == major && ($3 > minor || ($3 == minor && $0 != source)))')
  UPMERGE_BRANCHES="${UPMERGE_BRANCHES} master"
fi

# Fetch full history for each discovered upmerge branch.
for branch in $UPMERGE_BRANCHES; do
  git check-ref-format --branch "$branch" > /dev/null
  git remote set-branches --add upstream "$branch"
  git fetch upstream "+refs/heads/${branch}:refs/remotes/upstream/${branch}"
  if ! git show-ref --verify --quiet "refs/heads/${branch}"; then
    git branch --track "$branch" "upstream/$branch"
  fi
done


echo "Building $RELEASE_VERSION from ${CUT_RELEASE_BRANCH:-$RELEASE_BRANCH}"
if [[ "$VERSION_EXTRA" != alpha* && "$VERSION_EXTRA" != beta* ]]; then
  if [ "$POINT_RELEASE_BRANCH" != "$RELEASE_BRANCH" -a \
       "$RC_RELEASE_BRANCH" != "$RELEASE_BRANCH" -a \
       "$RC_RELEASE_BRANCH" != "$CUT_RELEASE_BRANCH" ]; then
    echo "******************************************" 1>&2
    echo -n "** WARNING: $RELEASE_VERSION probably belongs on " 1>&2
    echo -n "$POINT_RELEASE_BRANCH or $RC_RELEASE_BRANCH" 1>&2
    echo ", but is being cut from $RELEASE_BRANCH" 1>&2
    echo -ne '\007\007\007'
    echo "******************************************" 1>&2
    sleep 15
  fi
fi

# Get going
git config user.name "$COMMITTER_NAME"
git config user.email "$COMMITTER_EMAIL"
git config user.signingkey  "$GPG_KEY"
git config commit.gpgsign true
git config tag.gpgSign true
git config merge.log true
# Keep NEWS for manual merging, as required by the PHP Git workflow.
git config merge.NEWS.name "Keep the NEWS file"
git config merge.NEWS.driver 'touch %A'
git remote set-url upstream --push "${PHP_REPO_PUSH}"
if [ -z "$VERSION_EXTRA" ] || [ "$CLONE_FROM_STAGING" = yes ]; then
  git remote add staging "$PHP_REPO_STAGING"
fi

GPG_TTY=$(tty)
export GPG_TTY

if [ ! -z "${CUT_RELEASE_BRANCH}" ]; then
  echo "Cutting ${CUT_RELEASE_BRANCH} from ${RELEASE_BRANCH}"
  git checkout -b "${CUT_RELEASE_BRANCH}"
fi

# Update CREDITS
cd /workspace/php-src
scripts/dev/credits
if [ ! -z "$(git diff ext/standard/credits_{ext,sapi}.h)" ]; then
  git add ext/standard/credits_{ext,sapi}.h
  git commit -m "Update CREDITS for PHP ${RELEASE_VERSION}"
  git show | cat -
fi

# Bump API numbers if requested
if [[ "$BUMP_API" == "1" ]]; then
  bump_api() {
    API_DATE=$(date +%y%m%d -d "$RELEASE_DATE")
    sed -i -E -e "s/(define ${2}\\s.*)[0-9]{6}/\\1${API_DATE}/" "$1"
    git add "$1"
  }

  bump_api "main/php.h" "PHP_API_VERSION"
  bump_api "Zend/zend_extensions.h" "ZEND_EXTENSION_API_NO"
  bump_api "Zend/zend_modules.h" "ZEND_MODULE_API_NO"

  git commit -m "Prepare for PHP ${RELEASE_VERSION}"
fi

# Update NEWS
cd /workspace/php-src
PRE_RELEASE_COMMIT=$(git rev-parse HEAD)
NEWS_FILE_SLUG="$(date -d ${RELEASE_DATE} '+%d %b %Y'), PHP ${RELEASE_VERSION}"
NEWS_AMEND=
sed -i \
    -e "s/?? ??? \(????\|[0-9]\{4\}\),.*/${NEWS_FILE_SLUG}/g" \
    NEWS
if [ ! -z "$(git diff -- NEWS)" ]; then
  NEWS_AMEND=--amend
  git add NEWS
  git commit -m "Update NEWS for PHP ${RELEASE_VERSION}"
  git show | cat -
elif [ -z "$(grep "${NEWS_FILE_SLUG}" NEWS)" ]; then
  echo "NEWS file has neither target release date, nor ?? ??? placeholder" 1>&2
  echo "Correct this and try again." 1>&2
  exit 1
fi

# Version bump will be on a spur ending at tag:php-${RELEASE_VERSION}
# NEWS bump will be on ${RELEASE_BRANCH}
SPURBASE_COMMIT=$(git rev-parse HEAD)
if [ -z "$VERSION_EXTRA" ] && [ -z "$RELEASE_NEXT" ]; then
  SPURBASE_COMMIT=$PRE_RELEASE_COMMIT
fi

# Update versions
cd /workspace/php-src
. /update-versions.sh

# commit
cd /workspace/php-src
git commit ${NEWS_AMEND} -m "Update versions for PHP ${RELEASE_VERSION}"

git show | cat -
TAG_COMMIT=$(git rev-parse HEAD)

########

make_test() {
  LOGEXT="nts"
  if [ "$2" -eq 1 ]; then
    LOGEXT="zts"
  fi
  if [ "$1" -eq 1 ]; then
    LOGEXT="debug-$LOGEXT"
  fi
  echo "----------------------"
  echo "Building PHP $LOGEXT"

  # Build PHP
  mkdir -p /workspace/log
  cd /workspace/php-src
  git clean -xfdq

  CONFIG_LOG_FILE=/workspace/log/config.$LOGEXT.log
  MAKE_LOG_FILE=/workspace/log/make.$LOGEXT.log
  TEST_LOG_FILE=/workspace/log/tests.$LOGEXT.log

  CONFIG_ARGS=""
  if [ "$1" -eq 1 ]; then
    CONFIG_ARGS="$CONFIG_ARGS --enable-debug"
  fi
  if [ "$2" -eq 1 ]; then
    CONFIG_ARGS="$CONFIG_ARGS --enable-zts"
  fi

  ./buildconf --force
  ./configure --disable-all $CONFIG_ARGS --enable-opcache-jit 2>&1 | tee $CONFIG_LOG_FILE
  make -j${MAKE_JOBS} 2>&1 | tee $MAKE_LOG_FILE

  BUILT_VERSION=$(./sapi/cli/php -n -v | head -n 1 | cut -d " " -f 2)
  if [ "$BUILT_VERSION" != "$RELEASE_VERSION" ]; then
    echo "**Panic: RELEASE_VERSION=${RELEASE_VERSION}, but BUILT_VERSION=${BUILT_VERSION}"
    exit 1
  fi

  REPORT_EXIT_STATUS="${ABORT_ON_TEST_FAILURES:-1}" \
    sapi/cli/php run-tests.php -q -j${TEST_JOBS} -s ${TEST_LOG_FILE} --show-diff -g "FAIL" --offline 2>&1
}

MAKE_TESTS="${MAKE_TESTS:-2}"
if [ "${MAKE_TESTS}" -ge 1 ]; then
  # 0 No tests
  # 1 Debug-ZTS only
  # 2 All tests
  if [ "${MAKE_TESTS}" -ge 2 ]; then
    make_test 0 0
    make_test 0 1
    make_test 1 0
  fi
  make_test 1 1
fi

# Make tarballs/stubs and relocate them
cd /workspace/php-src
echo "-----------------"
echo "Bundling tarballs"
git tag "php-$RELEASE_VERSION" "$TAG_COMMIT" -m "Tag for php-$RELEASE_VERSION"
scripts/dev/makedist "php-$RELEASE_VERSION"
scripts/dev/gen_verify_stub $RELEASE_VERSION $GPG_KEY > php-$RELEASE_VERSION.manifest

# Back off of release spur now that we've tagged.
git reset "${SPURBASE_COMMIT}" --hard

# Update NEWS (if requested)
cd /workspace/php-src
if [ ! -z "$RELEASE_NEXT" ]; then
  sed -i \
      -e "3s/^/?? ??? ????, PHP ${RELEASE_NEXT}\n\n\n/" \
      NEWS
  git add NEWS

  CURRENT_RELEASE=$RELEASE_VERSION

  # Parse next version
  . /parse-version.sh ${RELEASE_NEXT}

  if [ -n "$VERSION_EXTRA" ]; then
    git commit ${NEWS_AMEND} -m "[ci skip] Update NEWS for ${RELEASE_NEXT}"
  else
    VERSION_EXTRA="-dev"
    ZEND_VERSION=$CONFIGURED_ZEND_VERSION
    . /update-versions.sh

    git commit ${NEWS_AMEND} -m "${CUT_RELEASE_BRANCH:-$RELEASE_BRANCH} is now for PHP ${RELEASE_NEXT}-dev"
  fi

  # Restore initial version
  . /parse-version.sh "$CURRENT_RELEASE"
fi

# Prepare the source version branch independently of RELEASE_NEXT on the cut branch.
if [ -n "$FINAL_NEWS_DATE" ]; then
  NEXT_PATCH="${VERSION_MAJOR}.${VERSION_MINOR}.$((VERSION_PATCH + 1))"
  git checkout "$RELEASE_BRANCH"
  git checkout "$TAG_COMMIT" -- NEWS
  # On the parent branch, record the release under its final version.
  sed -i "3c\\$FINAL_NEWS_DATE, PHP ${VERSION_MAJOR}.${VERSION_MINOR}.${VERSION_PATCH}" NEWS
  sed -i -e "3s/^/?? ??? ????, PHP ${NEXT_PATCH}\n\n\n/" NEWS
  git add NEWS
  . /parse-version.sh "${NEXT_PATCH}-dev"
  ZEND_VERSION=$CONFIGURED_ZEND_VERSION
  . /update-versions.sh
  git commit -m "$RELEASE_BRANCH is now for PHP ${NEXT_PATCH}-dev"
  git checkout "$CUT_RELEASE_BRANCH"
  . /parse-version.sh "$RELEASE_VERSION_ORIGINAL"
fi

# Merge branch changes upwards, never the release tag's version spur.
if [ "$UPMERGE_TO_MASTER" = yes ] && [ -n "$UPMERGE_BRANCHES" ]; then
  RETURN_BRANCH=$(git branch --show-current)
  MERGE_SOURCE=$RELEASE_BRANCH
  for branch in $UPMERGE_BRANCHES; do
    git checkout "$branch"
    if ! git merge --no-ff --no-commit "$MERGE_SOURCE"; then
      if ! git rev-parse --verify -q MERGE_HEAD > /dev/null; then
        echo "Upmerge from $MERGE_SOURCE to $branch failed" >&2
        exit 1
      fi
    fi
    if git rev-parse --verify -q MERGE_HEAD > /dev/null; then
      git restore --source=HEAD --staged --worktree -- NEWS main/php_version.h Zend/zend.h "$CONFIGURE_AC"
      if [ -n "$(git diff --name-only --diff-filter=U)" ]; then
        echo "Upmerge from $MERGE_SOURCE to $branch has conflicts; resolve them and continue manually" >&2
        exit 1
      fi
      git commit -m "Merge branch '$MERGE_SOURCE' into $branch"
    fi
    MERGE_SOURCE=$branch
  done
  git checkout "$RETURN_BRANCH"
fi

# Truncate COMMIT hash for readability
TAG_COMMIT=$(echo "${TAG_COMMIT}" | cut -c 1-10)

# Output finalization instructions
echo ""
echo "-----------------"
echo "Tarballs prepared"
echo "-----------------"
echo ""

FINAL_RELEASE_BRANCH=${CUT_RELEASE_BRANCH:-$RELEASE_BRANCH}
REVIEW_BRANCHES=("$FINAL_RELEASE_BRANCH")
if [ "$RELEASE_BRANCH" = "$POINT_RELEASE_BRANCH" ] && \
   [ "$CUT_RELEASE_BRANCH" = "$RC_RELEASE_BRANCH" ]; then
  REVIEW_BRANCHES+=("$RELEASE_BRANCH")
fi
declare -A UPMERGED_BRANCHES=()
for branch in $UPMERGE_BRANCHES; do
  REVIEW_BRANCHES+=("$branch")
  UPMERGED_BRANCHES[$branch]=1
done

echo "Review the release tag:"
echo "$ cd php-src"
echo "$ git log -p 'upstream/${RELEASE_BRANCH}..php-${RELEASE_VERSION}'"
echo ""
echo "Review the prepared branches:"
declare -A REVIEWED_BRANCHES=()
for branch in "${REVIEW_BRANCHES[@]}"; do
  if [ -n "${REVIEWED_BRANCHES[$branch]:-}" ]; then
    continue
  fi
  REVIEWED_BRANCHES[$branch]=1
  BASE_BRANCH=$branch
  if [ "$branch" = "$CUT_RELEASE_BRANCH" ]; then
    BASE_BRANCH=$RELEASE_BRANCH
  fi
  if [ -n "${UPMERGED_BRANCHES[$branch]:-}" ]; then
    echo "$ git log --graph --oneline 'upstream/${BASE_BRANCH}..${branch}'"
  else
    echo "$ git log -p 'upstream/${BASE_BRANCH}..${branch}'"
  fi
done
echo ""

if [ -z "$VERSION_EXTRA" ]; then
  echo "Packaging day: keep the stable release private."
  printf "%s" "$ git push --atomic staging 'php-$RELEASE_VERSION'"
  if git show-ref --verify --quiet "refs/heads/$RC_RELEASE_BRANCH"; then
    printf " '%s'" "$RC_RELEASE_BRANCH"
  fi
  echo ""
  echo ""
  echo "Stage the tarballs and signatures:"
  echo "- Copy workspace/php-src/php-$RELEASE_VERSION.tar.{gz,bz2,xz}{,.asc} to your web-php-distributions-staging clone."
  echo "- Commit those files and push its main branch. Keep a copy for announcement day."
  echo "- If sharing the manifest as a Gist, create a secret Gist:"
  echo "$ gh gist create php-$RELEASE_VERSION.manifest"
  echo ""
  echo "- Contact release-managers@php.net for Windows build creation using the staged tag and tarballs."
  echo ""
  echo "Announcement day: publish after coordinating security releases with the other release managers."
  printf "%s" "$ git push --atomic upstream 'php-$RELEASE_VERSION'"
  for branch in "${REVIEW_BRANCHES[@]}"; do
    if [ -n "${REVIEWED_BRANCHES[$branch]:-}" ]; then
      printf " '%s'" "$branch"
      unset 'REVIEWED_BRANCHES[$branch]'
    fi
  done
  echo ""
  echo "- Copy the archives and signatures to web-php-distributions, commit, and push its master branch."
else
  echo "After review, push to ${PHP_REPO_PUSH}:"
  printf "%s" "$ git push --atomic upstream 'php-$RELEASE_VERSION'"
  for branch in "${REVIEW_BRANCHES[@]}"; do
    if [ -n "${REVIEWED_BRANCHES[$branch]:-}" ]; then
      printf " '%s'" "$branch"
      unset 'REVIEWED_BRANCHES[$branch]'
    fi
  done
  echo ""
  echo ""
  echo "Make the tarballs available for testing:"
  echo "$ scp workspace/php-src/php-$RELEASE_VERSION.tar.{gz,bz2,xz}{,.asc} downloads.internal.php.net:public_html/"
fi
if [ -n "$VERSION_EXTRA" ]; then
  echo "- Contact release-managers@php.net for Windows build creation"
fi
if [ ! -z "${CUT_RELEASE_BRANCH}" ] && [ "$RELEASE_BRANCH" != "$POINT_RELEASE_BRANCH" ]; then
  echo "- Bump version in ${RELEASE_BRANCH}"
fi
if [ -z "$VERSION_EXTRA" ]; then
  echo "- Follow docs/release-process.md in php-src for the stable release steps."
fi
echo ""

echo "Announcement manifest: php-$RELEASE_VERSION.manifest"

# Return ownership only after all Git commands have finished.
if [ ! -z "$COMMITTER_UID" -a ! -z "$COMMITTER_GID" ]; then
  chown -R "${COMMITTER_UID}:${COMMITTER_GID}" /workspace/php-src
fi
