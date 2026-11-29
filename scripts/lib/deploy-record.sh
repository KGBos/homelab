# Failure-safe publication of a deployment record plus its Compose snapshot.
# Callers: scripts/deploy (write_metadata) and scripts/rollback.
# Requires scripts/lib/ui.sh (hl_onoe) to already be sourced.
#
# This is the single publisher for both paths (#466, #546). Callers build the
# JSON (deploy records working_tree_dirty; rollback records rollback:true and
# the historical commit). This function only publishes.
#
# Contract:
# - Both artifacts are written to sibling staging names first
#   (<app>.json.new, <app>/compose.yaml.new). Nothing is written directly over
#   a live artifact, so a failed install cannot tear a published file.
# - Only when both are staged is the pair committed: snapshot rename first,
#   then the record. The record rename is the commit point consumers key on,
#   so a visible record can never be ahead of its snapshot.
# - Any failure leaves the previous record byte-identical, removes staging
#   files, and prints recovery steps. The narrow residual window (snapshot
#   rename succeeded, record rename failed) cannot present a record ahead of
#   its snapshot; doctor reports it as deploy.drift and a retry repairs the
#   pair.

hl_publish_deployment_record() {
  local app="$1" record_src="$2" snapshot_src="$3" meta_dir="$4"
  local staged_record="$meta_dir/$app.json.new"
  local staged_snapshot="$meta_dir/$app/compose.yaml.new"
  local rc=0

  sudo -n install -d -m 0755 "$meta_dir/$app" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    sudo -n install -m 0644 "$snapshot_src" "$staged_snapshot" || rc=$?
  fi
  if [[ "$rc" -eq 0 ]]; then
    sudo -n install -m 0644 "$record_src" "$staged_record" || rc=$?
  fi
  if [[ "$rc" -eq 0 ]]; then
    sudo -n mv -f "$staged_snapshot" "$meta_dir/$app/compose.yaml" || rc=$?
  fi
  if [[ "$rc" -eq 0 ]]; then
    sudo -n mv -f "$staged_record" "$meta_dir/$app.json" || rc=$?
  fi
  if [[ "$rc" -ne 0 ]]; then
    sudo -n rm -f "$staged_snapshot" "$staged_record" 2>/dev/null || true
    hl_onoe "${app}: previous deployments/${app}.json and compose snapshot were left unchanged; staging files removed."
    hl_onoe "${app}: containers may already be running the new Compose definition; inspect them, then retry this command to publish the record or restore from the pre-mutation backup."
  fi
  return "$rc"
}
