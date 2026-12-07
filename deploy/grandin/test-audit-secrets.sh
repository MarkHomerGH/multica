#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
scratch_dir=$(mktemp -d /tmp/multica-audit.XXXXXX)
socket_dir=$scratch_dir/socket
data_dir=$scratch_dir/data
cluster_started=false
cleanup() {
  if [[ $cluster_started == true ]]; then
    /opt/homebrew/bin/pg_ctl -D "$data_dir" -m immediate -w stop >/dev/null 2>&1 || true
  fi
  rm -rf "$scratch_dir"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

mkdir "$socket_dir"
if ! /opt/homebrew/bin/initdb -D "$data_dir" -A trust -U audit_test >"$scratch_dir/initdb.log" 2>&1; then
  echo 'FAIL setup: initdb failed'
  cat "$scratch_dir/initdb.log"
  exit 1
fi
printf "\nlisten_addresses = ''\nunix_socket_directories = '%s'\n" "$socket_dir" >> "$data_dir/postgresql.conf"
cluster_started=true
if ! /opt/homebrew/bin/pg_ctl -D "$data_dir" -w start >"$scratch_dir/pg_ctl.log" 2>&1; then
  echo 'FAIL setup: PostgreSQL could not start'
  cat "$scratch_dir/pg_ctl.log"
  exit 1
fi

psql_cmd=(/opt/homebrew/bin/psql -h "$socket_dir" -U audit_test -d postgres -v ON_ERROR_STOP=1 -Atq)
if ! "${psql_cmd[@]}" <<'SQL'
CREATE TABLE agent (custom_env jsonb, mcp_config jsonb, runtime_config jsonb, custom_args jsonb, custom_env_sealed text, custom_args_sealed text, mcp_config_sealed text);
CREATE TABLE workspace_mcp_server (config_sealed text);
CREATE TABLE agent_task_queue (runtime_mcp_overlay jsonb);
CREATE TABLE autopilot_trigger (signing_secret text, webhook_token text);
CREATE TABLE cloud_agent_connection ();
CREATE TABLE channel_typing_reaction ();
CREATE TABLE agent_runtime (provider text);
CREATE TABLE workspace_invitation (status text, expires_at timestamptz);
CREATE TABLE workspace (id text);
CREATE TABLE "user" (id text, email text, deleted_at timestamptz);
CREATE TABLE member (workspace_id text, user_id text, role text);
CREATE TABLE wecom_install_session ();
CREATE TABLE weixin_login_session ();
CREATE TABLE weixin_account_state ();
CREATE TABLE channel_installation ();
CREATE TABLE workspace_composio_connection ();
CREATE TABLE agent_app ();
CREATE TABLE app_action_rule ();
CREATE TABLE app_action_request ();
CREATE TABLE app_tool_call ();
CREATE TABLE workspace_app_setting ();
CREATE TABLE app_tool_class_override ();
CREATE TABLE remote_app_oauth_client ();
CREATE TABLE remote_app_connection ();
CREATE TABLE data_encryption_key ();
SQL
then
  echo 'FAIL setup: schema creation failed'
  exit 1
fi

failures=0
has_line() {
  [[ $'\n'"$1"$'\n' == *$'\n'"$2"$'\n'* ]]
}
run_case() {
  local case_name=$1 expected_name=$2 change_sql=${3:-}
  local output status found_line= line invariant
  if ! "${psql_cmd[@]}" <<'SQL'
TRUNCATE agent, workspace_mcp_server, agent_task_queue, autopilot_trigger,
  cloud_agent_connection, channel_typing_reaction, agent_runtime, workspace_invitation,
  workspace, "user", member, wecom_install_session, weixin_login_session,
  weixin_account_state, channel_installation, workspace_composio_connection,
  agent_app, app_action_rule, app_action_request, app_tool_call,
  workspace_app_setting, app_tool_class_override, remote_app_oauth_client,
  remote_app_connection, data_encryption_key;
INSERT INTO workspace (id) VALUES ('main'), ('research');
INSERT INTO "user" (id, email) VALUES ('owner', 'owner@example.invalid'), ('research', 'research-runner@agents.grandin.invalid');
INSERT INTO member (workspace_id, user_id, role) VALUES
  ('main', 'owner', 'owner'),
  ('research', 'owner', 'owner'),
  ('research', 'research', 'member');
SQL
  then
    echo "FAIL $case_name: baseline setup failed"
    (( failures += 1 ))
    return
  fi
  if [[ -n $change_sql ]] && ! "${psql_cmd[@]}" -c "$change_sql"; then
    echo "FAIL $case_name: case setup failed"
    (( failures += 1 ))
    return
  fi
  if output=$(PSQL_CMD="${psql_cmd[*]}" bash "$script_dir/audit-secrets.sh" 2>&1); then
    status=0
  else
    status=$?
  fi
  if [[ $expected_name == OK ]]; then
    if (( status != 0 )) || ! has_line "$output" 'OK: no secrets in Multica DB'; then
      echo "FAIL $case_name: expected exit 0 and OK line, got exit $status"
      (( failures += 1 ))
      return
    fi
    for invariant in invariant.workspaces_over_two invariant.owners_over_one invariant.unexpected_people invariant.research_login_overreach; do
      if ! has_line "$output" "$invariant 0"; then
        echo "FAIL $case_name: $invariant was not printed as 0"
        (( failures += 1 ))
        return
      fi
    done
  else
    while IFS= read -r line; do
      if [[ $line == FOUND:* ]]; then found_line=$line; fi
    done <<< "$output"
    if (( status != 1 )) || [[ " ${found_line#FOUND: } " != *" $expected_name "* ]]; then
      echo "FAIL $case_name: expected exit 1 with $expected_name in FOUND, got exit $status (${found_line:-no FOUND line})"
      (( failures += 1 ))
      return
    fi
    if [[ $case_name == second_owner ]] && ! has_line "$output" 'invariant.unexpected_people 0'; then
      echo "FAIL $case_name: second owner was counted as unexpected"
      (( failures += 1 ))
      return
    fi
  fi
  echo "PASS $case_name"
}

run_case approved_shape OK
run_case third_workspace invariant.workspaces_over_two "INSERT INTO workspace (id) VALUES ('extra')"
run_case second_owner invariant.owners_over_one "INSERT INTO \"user\" (id, email) VALUES ('other', 'other@example.invalid'); INSERT INTO member (workspace_id, user_id, role) VALUES ('main', 'other', 'owner')"
run_case unassigned_live_user invariant.unexpected_people "INSERT INTO \"user\" (id, email) VALUES ('other', 'other@example.invalid')"
run_case extra_plain_member invariant.unexpected_people "INSERT INTO \"user\" (id, email) VALUES ('other', 'other@example.invalid'); INSERT INTO member (workspace_id, user_id, role) VALUES ('main', 'other', 'member')"
run_case deleted_member invariant.unexpected_people "INSERT INTO \"user\" (id, email, deleted_at) VALUES ('other', 'other@example.invalid', now()); INSERT INTO member (workspace_id, user_id, role) VALUES ('main', 'other', 'member')"
run_case research_admin invariant.research_login_overreach "UPDATE member SET role = 'admin' WHERE user_id = 'research'"
run_case research_two_rooms invariant.research_login_overreach "INSERT INTO member (workspace_id, user_id, role) VALUES ('main', 'research', 'member')"
run_case guest_member invariant.guests "INSERT INTO member (workspace_id, user_id, role) VALUES ('main', 'owner', 'guest')"
run_case secret_custom_env agent.custom_env "INSERT INTO agent (custom_env) VALUES ('{\"TOKEN\":\"test\"}'::jsonb)"
run_case research_email_case OK "UPDATE \"user\" SET email = 'Research-Runner@Agents.Grandin.Invalid' WHERE id = 'research'"

if (( failures > 0 )); then
  echo "$failures case(s) failed"
  exit 1
fi
echo 'ALL PASS'
