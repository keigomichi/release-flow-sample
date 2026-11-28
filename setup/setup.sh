#!/usr/bin/env bash
# release-flow-sample の environment / secret / variable / ruleset を作る。何度流してもよい（あれば更新する）。
# 使い方:
#   APP_ID=<App ID> APP_CLIENT_ID=<Client ID> APP_PEM=<秘密鍵の .pem のパス> bash setup/setup.sh
# 任意: REPO（既定 keigomichi/release-flow-sample）、STORE_REVIEWER（既定 gh でログイン中のユーザー）
set -euo pipefail

REPO="${REPO:-keigomichi/release-flow-sample}"
: "${APP_ID:?APP_ID（GitHub App の App ID）を指定する}"
: "${APP_CLIENT_ID:?APP_CLIENT_ID（GitHub App の Client ID）を指定する}"
: "${APP_PEM:?APP_PEM（GitHub App の秘密鍵 .pem のパス）を指定する}"
[ -f "$APP_PEM" ] || { echo "APP_PEM が見つからない: $APP_PEM" >&2; exit 1; }
STORE_REVIEWER="${STORE_REVIEWER:-$(gh api user -q .login)}"
REVIEWER_ID=$(gh api "users/${STORE_REVIEWER}" -q .id)
ADMIN_ROLE_ID=5     # Repository admin

enc() { jq -rn --arg v "$1" '$v|@uri'; }

# environment を作り、Deployment branches / tags を 1 つのパターンに限る
put_env() {
  local name="$1" policy_type="$2" pattern="$3" extra="${4:-}"
  [ -n "$extra" ] || extra='{}'
  echo "== environment ${name}（${policy_type}: ${pattern}）"
  jq -n --argjson extra "$extra" '{
      can_admins_bypass: false,
      deployment_branch_policy: {protected_branches: false, custom_branch_policies: true}
    } + $extra' \
    | gh api -X PUT "repos/${REPO}/environments/$(enc "$name")" --input - >/dev/null || return 1
  local existing
  existing=$(gh api "repos/${REPO}/environments/$(enc "$name")/deployment-branch-policies" \
    -q ".branch_policies[] | select(.name == \"${pattern}\" and .type == \"${policy_type}\") | .id")
  if [ -z "$existing" ]; then
    gh api "repos/${REPO}/environments/$(enc "$name")/deployment-branch-policies" \
      -f name="$pattern" -f type="$policy_type" >/dev/null
  fi
}

put_env release branch main
put_env tag branch main
put_env "build/store_app" tag '*.*.*-*'
# private repo では Required reviewers は Enterprise プランだけなので、付けられなければ承認なしで作る
if ! put_env store tag '*.*.*-*' "$(jq -n --argjson id "$REVIEWER_ID" \
  '{reviewers: [{type: "User", id: $id}], prevent_self_review: true, wait_timer: 0}')"; then
  echo "!! store に Required reviewers を付けられなかった。承認なしで作る" >&2
  put_env store tag '*.*.*-*'
fi

echo "== secrets / variables"
for env in release tag; do
  gh secret set TAGGER_APP_CLIENT_ID --repo "$REPO" --env "$env" --body "$APP_CLIENT_ID"
  gh secret set TAGGER_APP_PRIVATE_KEY --repo "$REPO" --env "$env" < "$APP_PEM"
done
gh secret set STORE_API_KEY --repo "$REPO" --env store --body "dummy-store-api-key"
gh variable set REQUIRED_APPROVALS --repo "$REPO" --body 1

# 同じ名前の ruleset があれば更新し、なければ作る
put_ruleset() {
  local body="$1" name id
  name=$(jq -r .name <<<"$body")
  id=$(gh api "repos/${REPO}/rulesets" -q ".[] | select(.name == \"${name}\") | .id")
  echo "== ruleset ${name}"
  local out
  if [ -n "$id" ]; then
    out=$(gh api -X PUT "repos/${REPO}/rulesets/${id}" --input - <<<"$body" 2>&1) || { echo "$out" >&2; return 1; }
  else
    out=$(gh api -X POST "repos/${REPO}/rulesets" --input - <<<"$body" 2>&1) || { echo "$out" >&2; return 1; }
  fi
}

put_ruleset "$(jq -n '{
  name: "main", target: "branch", enforcement: "active",
  conditions: {ref_name: {include: ["~DEFAULT_BRANCH"], exclude: []}},
  bypass_actors: [],
  rules: [
    {type: "deletion"}, {type: "non_fast_forward"},
    {type: "pull_request", parameters: {
      required_approving_review_count: 1, dismiss_stale_reviews_on_push: false,
      require_code_owner_review: false, require_last_push_approval: false,
      required_review_thread_resolution: false}}
  ]}')"

put_ruleset "$(jq -n '{
  name: "release-hotfix", target: "branch", enforcement: "active",
  conditions: {ref_name: {include: ["refs/heads/release-*", "refs/heads/hotfix-*"], exclude: []}},
  bypass_actors: [],
  rules: [
    {type: "deletion"}, {type: "non_fast_forward"},
    {type: "pull_request", parameters: {
      required_approving_review_count: 0, dismiss_stale_reviews_on_push: false,
      require_code_owner_review: false, require_last_push_approval: false,
      required_review_thread_resolution: false}}
  ]}')"

put_ruleset "$(jq -n --argjson app "$APP_ID" --argjson admin "$ADMIN_ROLE_ID" '{
  name: "release-tags", target: "tag", enforcement: "active",
  conditions: {ref_name: {include: ["refs/tags/*.*.*-*"], exclude: []}},
  bypass_actors: [
    {actor_type: "Integration", actor_id: $app, bypass_mode: "always"},
    {actor_type: "RepositoryRole", actor_id: $admin, bypass_mode: "always"}
  ],
  rules: [{type: "creation"}, {type: "update"}, {type: "deletion"}, {type: "non_fast_forward"}]
}')"

echo "完了"
