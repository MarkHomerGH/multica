#!/usr/bin/env bash
set -euo pipefail

if [[ ${1:-} == --help && $# -eq 1 ]]; then
  echo 'usage: audit-secrets.sh'
  exit 0
fi
if (( $# != 0 )); then
  echo 'usage: audit-secrets.sh' >&2
  exit 2
fi

script_path=${BASH_SOURCE[0]}
case $script_path in
  */*) script_dir=${script_path%/*} ;;
  *) script_dir=. ;;
esac
REPO_ROOT=$(cd "$script_dir/../.." && pwd -P)
MC=${MC:-$REPO_ROOT/deploy/grandin/mc}
read -r -a psql_cmd <<< "${PSQL_CMD:-$MC exec -T postgres psql -U multica -d multica -v ON_ERROR_STOP=1 -Atq}"
if (( ${#psql_cmd[@]} == 0 )); then
  echo 'ERROR: PSQL_CMD is empty' >&2
  exit 2
fi

echo 'Checking Multica DB for secrets'
if ! results=$("${psql_cmd[@]}" 2>/dev/null <<'SQL'
-- Keep this login in sync with check-env-drift.sh.
WITH audit_constants AS (
  SELECT 'research-runner@agents.grandin.invalid'::text AS research_login
)
SELECT 'agent.custom_env', count(*) FROM agent WHERE custom_env IS NOT NULL AND custom_env <> '{}'::jsonb
UNION ALL SELECT 'agent.mcp_config', count(*) FROM agent WHERE mcp_config IS NOT NULL AND mcp_config NOT IN ('null'::jsonb,'{}'::jsonb)
UNION ALL SELECT 'agent.runtime_config.gateway.token', count(*) FROM agent WHERE coalesce(runtime_config#>>'{gateway,token}','')<>''
UNION ALL SELECT 'workspace_mcp_server', count(*) FROM workspace_mcp_server
UNION ALL SELECT 'agent_task_queue.runtime_mcp_overlay', count(*) FROM agent_task_queue WHERE runtime_mcp_overlay IS NOT NULL
UNION ALL SELECT 'autopilot_trigger.signing_secret', count(*) FROM autopilot_trigger WHERE coalesce(signing_secret,'')<>''
UNION ALL SELECT 'autopilot_trigger.webhook_token', count(*) FROM autopilot_trigger WHERE coalesce(webhook_token,'')<>''
UNION ALL SELECT 'agent.custom_args', count(*) FROM agent WHERE custom_args::text ~* '(key|token|secret|password)'
UNION ALL SELECT 'cloud_agent_connection', count(*) FROM cloud_agent_connection
UNION ALL SELECT 'channel_typing_reaction', count(*) FROM channel_typing_reaction
UNION ALL SELECT 'agent_runtime.qoder_cloud', count(*) FROM agent_runtime WHERE provider = 'qoder_cloud'
UNION ALL SELECT 'workspace_invitation.pending', count(*) FROM workspace_invitation WHERE status = 'pending' AND expires_at > now()
UNION ALL SELECT 'invariant.workspaces_over_two', GREATEST(count(*) - 2, 0) FROM workspace
UNION ALL SELECT 'invariant.owners_over_one', GREATEST(count(DISTINCT user_id) - 1, 0) FROM member WHERE role = 'owner'
UNION ALL SELECT 'invariant.unexpected_people', count(*) FROM (
  SELECT id AS user_id FROM "user" WHERE deleted_at IS NULL
  UNION
  SELECT user_id FROM member
) people WHERE NOT EXISTS (
  SELECT 1 FROM member owner_member WHERE owner_member.user_id = people.user_id AND owner_member.role = 'owner'
) AND NOT EXISTS (
  SELECT 1 FROM "user" research
  WHERE research.id = people.user_id
    AND lower(research.email) = (SELECT research_login FROM audit_constants)
)
UNION ALL SELECT 'invariant.research_login_overreach', count(*) FILTER (WHERE m.role <> 'member') + GREATEST(count(*) - 1, 0)
FROM member m JOIN "user" research ON research.id = m.user_id
WHERE lower(research.email) = (SELECT research_login FROM audit_constants)
UNION ALL SELECT 'wecom_install_session', count(*) FROM wecom_install_session
UNION ALL SELECT 'weixin_login_session', count(*) FROM weixin_login_session
UNION ALL SELECT 'weixin_account_state', count(*) FROM weixin_account_state
UNION ALL SELECT 'channel_installation', count(*) FROM channel_installation
UNION ALL SELECT 'workspace_composio_connection', count(*) FROM workspace_composio_connection
UNION ALL SELECT 'agent_app', count(*) FROM agent_app
UNION ALL SELECT 'app_action_rule', count(*) FROM app_action_rule
UNION ALL SELECT 'app_action_request', count(*) FROM app_action_request
UNION ALL SELECT 'app_tool_call', count(*) FROM app_tool_call
UNION ALL SELECT 'workspace_app_setting', count(*) FROM workspace_app_setting
UNION ALL SELECT 'app_tool_class_override', count(*) FROM app_tool_class_override
UNION ALL SELECT 'remote_app_oauth_client', count(*) FROM remote_app_oauth_client
UNION ALL SELECT 'remote_app_connection', count(*) FROM remote_app_connection
UNION ALL SELECT 'data_encryption_key', count(*) FROM data_encryption_key
UNION ALL SELECT 'agent.custom_env_sealed', count(*) FROM agent WHERE custom_env_sealed IS NOT NULL
UNION ALL SELECT 'agent.custom_args_sealed', count(*) FROM agent WHERE custom_args_sealed IS NOT NULL
UNION ALL SELECT 'agent.mcp_config_sealed', count(*) FROM agent WHERE mcp_config_sealed IS NOT NULL
UNION ALL SELECT 'workspace_mcp_server.config_sealed', count(*) FROM workspace_mcp_server WHERE config_sealed IS NOT NULL
UNION ALL SELECT 'invariant.guests', count(*) FROM member WHERE role = 'guest';
SQL
); then
  echo 'ERROR: secret audit query failed' >&2
  exit 2
fi

expected=(
  agent.custom_env
  agent.mcp_config
  agent.runtime_config.gateway.token
  workspace_mcp_server
  agent_task_queue.runtime_mcp_overlay
  autopilot_trigger.signing_secret
  autopilot_trigger.webhook_token
  agent.custom_args
  cloud_agent_connection
  channel_typing_reaction
  agent_runtime.qoder_cloud
  workspace_invitation.pending
  invariant.workspaces_over_two
  invariant.owners_over_one
  invariant.unexpected_people
  invariant.research_login_overreach
  wecom_install_session
  weixin_login_session
  weixin_account_state
  channel_installation
  workspace_composio_connection
  agent_app
  app_action_rule
  app_action_request
  app_tool_call
  workspace_app_setting
  app_tool_class_override
  remote_app_oauth_client
  remote_app_connection
  data_encryption_key
  agent.custom_env_sealed
  agent.custom_args_sealed
  agent.mcp_config_sealed
  workspace_mcp_server.config_sealed
  invariant.guests
)
found=()
lines=0
while IFS= read -r line; do
  if [[ ! $line =~ ^([^\|]+)\|([0-9]+)$ ]]; then
    echo 'ERROR: invalid secret audit result' >&2
    exit 2
  fi
  name=${BASH_REMATCH[1]}
  count=${BASH_REMATCH[2]}
  if (( lines >= ${#expected[@]} )) || [[ $name != "${expected[lines]}" ]]; then
    echo 'ERROR: unexpected secret audit check' >&2
    exit 2
  fi
  echo "$name $count"
  if [[ $count != 0 ]]; then
    found+=("$name")
  fi
  (( lines += 1 ))
done <<< "$results"
if (( lines != ${#expected[@]} )); then
  echo 'ERROR: incomplete secret audit result' >&2
  exit 2
fi

if (( ${#found[@]} > 0 )); then
  echo "FOUND: ${found[*]}"
  exit 1
fi
echo 'OK: no secrets in Multica DB'
