#!/usr/bin/env bash
# Merge a Ruff release into Muff's `main`, and open a pull request that releases it as Muff.
#
# `.github/workflows/muff-sync-upstream.yml` runs this script every day; that file explains the
# overall process. The script can also run locally, from a clean checkout of Muff's `main` whose
# `origin` is `jsh9/muff`, with `gh` authenticated.
#
# The script creates two commits and pushes them together:
#
# 1. On `main`, a merge of Ruff's release tag. It keeps Muff's old version in `pyproject.toml`, so
#    pushing it does not release anything. Where Ruff changed the same code as Muff, `main` gets
#    Ruff's version of the whole file.
# 2. On `muff-release/<version>`, a commit that sets the new version in `pyproject.toml` and puts
#    Muff's changes back into the files from step 1. This is the pull request. It only shows what
#    Muff changes, not the thousands of files that Ruff changed.
#
# Environment variables (all optional):
#
#   RUFF_VERSION  The Ruff release to merge, for example `0.17.7`. Defaults to Ruff's latest release.
#   DRY_RUN       If `true`, merge locally but do not push or open a pull request.
#   MUFF_REPO     The repository to open the pull request in. Defaults to `jsh9/muff`. This must be
#                 given explicitly, because `gh` would otherwise default to the parent repository
#                 of the fork, `astral-sh/ruff`.
#   RUFF_URL      The Git URL to fetch Ruff's release tag from. Defaults to Ruff's GitHub repository.
#                 Only useful for testing this script against a local repository.

set -euo pipefail

# Arrays that may be empty are expanded as `${array[@]+"${array[@]}"}`, because older versions of
# Bash (such as the one that ships with macOS) treat an empty array as unset under `set -u`.

ruff_repo="astral-sh/ruff"
muff_repo="${MUFF_REPO:-jsh9/muff}"
dry_run="${DRY_RUN:-false}"

# Prints the version in a TOML file, which is the first line that starts with `version = `.
version_in() {
  sed -n 's/^version = "\(.*\)"$/\1/p' "$1" | head -n 1
}

# Whether version $1 is newer than version $2. `sort -V` also orders fork-only versions such as
# `0.17.6.1` after `0.17.6` and before `0.17.7`.
is_newer() {
  [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$1" ]]
}

# Opens the pull request for the release branch. Everything in the description comes from the
# difference between the two commits, so this also works for a branch that an earlier run pushed.
#
# Arguments: version, commit on `main`, commit on the release branch.
open_pull_request() {
  local version="$1" main_commit="$2" release_commit="$3"
  local branch="muff-release/${version}" title="Release Muff ${version}"
  local restored=() lost=() draft=() path body_file

  while IFS= read -r -d '' path; do
    if [[ "${path}" == "pyproject.toml" ]]; then
      continue
    elif git grep -qE '^<<<<<<< ' "${release_commit}" -- "${path}"; then
      restored+=("\`${path}\` (**has conflict markers**)")
    else
      restored+=("\`${path}\`")
    fi
  done < <(git diff -z --name-only "${main_commit}" "${release_commit}")

  # Check that Muff's changes are still there. A merge without conflicts can still drop one, for
  # example if Ruff moves the code that Muff changed to another file.
  expect() {
    if ! git grep -qF -e "$2" "${release_commit}" -- "$1"; then
      lost+=("\`$1\` no longer contains \`$2\`")
    fi
  }
  expect pyproject.toml 'name = "muff"'
  expect pyproject.toml "version = \"${version}\""
  expect crates/ruff/Cargo.toml 'default-run = "muff"'
  expect crates/ruff/Cargo.toml 'name = "muff"'
  expect crates/ruff/src/args.rs 'name = "muff"'
  expect python/ruff/_find_ruff.py 'ruff_exe = "muff"'
  expect crates/ruff_python_formatter/src/other/parameters.rs 'TwoLevelBlockIndent'

  body_file="$(mktemp)"
  {
    echo "Releases Muff ${version}. \`main\` already contains [Ruff ${version}](https://github.com/${ruff_repo}/releases/tag/${version}), so this pull request only shows Muff's own changes."
    echo
    echo "Merging this publishes Muff ${version} to GitHub and PyPI and then updates \`jsh9/muff-pre-commit\`."
    if [[ ${#restored[@]} -gt 0 || ${#lost[@]} -gt 0 ]]; then
      draft=(--draft)
      echo
      echo "## Needs attention"
    fi
    if [[ ${#restored[@]} -gt 0 ]]; then
      echo
      echo "Ruff changed the same code as Muff in these files. \`main\` has Ruff's version for now, and this pull request puts Muff's changes back:"
      echo
      printf -- '- %s\n' "${restored[@]}"
    fi
    if [[ ${#lost[@]} -gt 0 ]]; then
      echo
      echo "The merge may have dropped some of Muff's changes:"
      echo
      printf -- '- %s\n' "${lost[@]}"
    fi
    if [[ ${#draft[@]} -gt 0 ]]; then
      echo
      echo "Fix these on the branch \`${branch}\`, then mark this pull request as ready for review."
    fi
  } > "${body_file}"

  if [[ "${dry_run}" == "true" ]]; then
    echo "Dry run: not pushing or opening a pull request. It would be:"
    echo
    echo "# ${title}"
    cat "${body_file}"
    echo
    git --no-pager diff --stat "${main_commit}" "${release_commit}"
    return
  fi
  gh pr create --repo "${muff_repo}" --base main --head "${branch}" \
    --title "${title}" --body-file "${body_file}" ${draft[@]+"${draft[@]}"}
}

version="${RUFF_VERSION:-}"
if [[ -z "${version}" ]]; then
  version="$(gh release view --repo "${ruff_repo}" --json tagName --jq .tagName)"
fi
if [[ ! "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "::error::'${version}' is not a Ruff release version of the form X.Y.Z."
  exit 1
fi

muff_version="$(version_in pyproject.toml)"
if ! is_newer "${version}" "${muff_version}"; then
  echo "Muff ${muff_version} already includes Ruff ${version}. Nothing to do."
  exit 0
fi

# If `main` contains a newer Ruff release than Muff's version, an earlier run merged that release
# and its pull request has not been merged yet. Don't merge another Ruff release before that:
# `main` may be missing Muff's changes, which only that pull request puts back.
merged_version="$(version_in crates/ruff/Cargo.toml)"
if [[ ! "${merged_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "::error::Could not read the version of Ruff that \`main\` contains from crates/ruff/Cargo.toml."
  exit 1
fi
if is_newer "${merged_version}" "${muff_version}"; then
  branch="muff-release/${merged_version}"
  state="$(gh pr list --repo "${muff_repo}" --head "${branch}" --state all --limit 1 \
    --json state --jq '.[].state')"
  if [[ "${state}" == "OPEN" ]]; then
    echo "::notice::Muff ${merged_version} is waiting for its release pull request (${branch}) to be merged."
  elif [[ -z "${state}" ]] && git fetch --quiet origin "refs/heads/${branch}"; then
    echo "Branch ${branch} has no pull request yet, because an earlier run could not open it."
    open_pull_request "${merged_version}" "$(git merge-base HEAD FETCH_HEAD)" "$(git rev-parse FETCH_HEAD)"
  else
    echo "::error::\`main\` contains Ruff ${merged_version}, but Muff is still at ${muff_version} and there is no open pull request from ${branch} that releases it. Reopen and merge that pull request, or set the version in pyproject.toml to ${merged_version} by hand after checking that Muff's changes are all in \`main\`."
    exit 1
  fi
  exit 0
fi

# If the last release failed, `main` has to stay as it is, so that it can still be released.
released_tag="$(git ls-remote origin "refs/tags/${muff_version}")"
if [[ -z "${released_tag}" ]]; then
  echo "::error::Muff ${muff_version} has not been released yet. Finish that release before merging Ruff ${version}."
  exit 1
fi

echo "Merging Ruff ${version} into Muff ${muff_version}."
branch="muff-release/${version}"

# Ruff's tags are fetched outside `refs/tags/`, because Muff has its own tags with the same names.
git fetch --quiet --no-tags "${RUFF_URL:-https://github.com/${ruff_repo}.git}" \
  "+refs/tags/${version}:refs/ruff-tags/${version}"
ruff_commit="$(git rev-parse "refs/ruff-tags/${version}^{commit}")"
base_commit="$(git merge-base HEAD "${ruff_commit}")"
muff_commit="$(git rev-parse HEAD)"

git switch --quiet --detach

# A failing merge is fine here: the conflicts are handled below. A merge that fails for any other
# reason leaves no `MERGE_HEAD`.
git merge --no-ff --no-commit "${ruff_commit}" || true
if ! git rev-parse --quiet --verify MERGE_HEAD > /dev/null; then
  echo "::error::Could not start merging Ruff ${version} (${ruff_commit})."
  exit 1
fi

work_dir="$(mktemp -d)"

# `pyproject.toml`: Ruff bumps `version` in every release, right below the `name` line that Muff
# changes, so Git always sees a conflict. Merge the file again with Ruff's old name and version on
# Muff's side, and then put Muff's name and old version back.
set_name_and_version() {
  sed -e "/^\[project\]\$/,/^\[/ s/^name = \".*\"\$/name = \"$1\"/" \
    -e "/^\[project\]\$/,/^\[/ s/^version = \".*\"\$/version = \"$2\"/"
}
git show "${base_commit}:pyproject.toml" > "${work_dir}/base"
git show "${ruff_commit}:pyproject.toml" > "${work_dir}/theirs"
git show "${muff_commit}:pyproject.toml" \
  | set_name_and_version ruff "$(version_in "${work_dir}/base")" > "${work_dir}/ours"
if ! git merge-file "${work_dir}/ours" "${work_dir}/base" "${work_dir}/theirs"; then
  echo "::error::Ruff ${version} changed a part of pyproject.toml, other than the version, that Muff also changes. Merge this release by hand."
  exit 1
fi
set_name_and_version muff "${muff_version}" < "${work_dir}/ours" > pyproject.toml
git add pyproject.toml

# Other conflicts: take Ruff's version for `main`, and keep the version with both sides for the
# pull request.
#
# `git diff` runs at the same time as the loop. Without `diff.autoRefreshIndex=false`, it can lock the
# index while the loop changes it, which makes the script fail at random.
restore=()
while IFS= read -r -d '' path; do
  stages="$(git ls-files --unmerged -- "${path}" | cut -f 1 | cut -d ' ' -f 3 | tr -d '\n')"
  if [[ "${stages}" != *2* ]]; then
    # Muff does not have this file. If it is one of Ruff's workflows, Muff deleted it, and it stays
    # deleted. Otherwise, Ruff moved it out of the deleted workflows, so take it.
    if [[ "${path}" == .github/workflows/* || "${stages}" != *3* ]]; then
      git rm --quiet --force -- "${path}"
    else
      git checkout --quiet --theirs -- "${path}"
      git add -- "${path}"
    fi
    continue
  fi
  mkdir -p "${work_dir}/restore/$(dirname "${path}")"
  cp -p "${path}" "${work_dir}/restore/${path}"
  restore+=("${path}")
  if [[ "${stages}" == *3* ]]; then
    git checkout --quiet --theirs -- "${path}"
    git add -- "${path}"
  else
    git rm --quiet --force -- "${path}"
  fi
done < <(git -c diff.autoRefreshIndex=false diff -z --name-only --diff-filter=U)

# Ruff's workflows need Astral's paid runners, so Muff deletes them. Remove the ones that the merge
# adds back. `--force`, because the merge has staged changes to these files.
while IFS= read -r -d '' path; do
  if [[ "${path}" != .github/workflows/muff-* ]]; then
    git rm --quiet --force -- "${path}"
  fi
done < <(git ls-files -z -- .github/workflows)

git commit --quiet --no-verify -m "Merge Ruff ${version}" \
  -m "Merge the Ruff ${version} release (${ruff_commit}) into Muff. This does not release Muff ${version} yet."
main_commit="$(git rev-parse HEAD)"

set_name_and_version muff "${version}" < pyproject.toml > "${work_dir}/pyproject.toml"
cat "${work_dir}/pyproject.toml" > pyproject.toml
for path in ${restore[@]+"${restore[@]}"}; do
  mkdir -p "$(dirname "${path}")"
  cp -p "${work_dir}/restore/${path}" "${path}"
  git add -- "${path}"
done
git add pyproject.toml
git commit --quiet --no-verify -m "Release Muff ${version}"
release_commit="$(git rev-parse HEAD)"
rm -rf "${work_dir}"

if [[ "${dry_run}" != "true" ]]; then
  # `--atomic`, so that `main` never gets the merge without the branch that puts Muff's changes back.
  git push --quiet --atomic origin \
    "${main_commit}:refs/heads/main" "${release_commit}:refs/heads/${branch}"
fi
open_pull_request "${version}" "${main_commit}" "${release_commit}"
