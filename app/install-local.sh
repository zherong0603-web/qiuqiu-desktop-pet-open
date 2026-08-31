#!/bin/zsh
set -euo pipefail
umask 077

ROOT=${0:A:h}
APP_TARGET="$HOME/Applications/球球陪伴.app"
APP_EXECUTABLE="$APP_TARGET/Contents/MacOS/QiuqiuCompanion"
SUPPORT="$HOME/Library/Application Support/QiuqiuCompanion"
COMMANDS="$SUPPORT/Commands"
STATUS="$SUPPORT/status.json"
STATE_V1="$SUPPORT/state.json"
STATE_V2="$SUPPORT/state-v2.json"
MIGRATE_MARKER="$SUPPORT/migrate-login-item"
STAMP="$(/bin/date +%Y%m%d-%H%M%S)-$$"
BACKUP_ROOT="$SUPPORT/Backups"
BACKUP="$BACKUP_ROOT/v2-migration-$STAMP"
BACKUP_INCOMPLETE="$BACKUP_ROOT/.v2-migration-$STAMP.incomplete"
LOCK_DIR="$SUPPORT/.v2-migration.lock"
STAGING="$HOME/Applications/.球球陪伴.app.staging-$STAMP"
CLI_TARGET="$HOME/.local/bin/qiuqiu-companionctl"
CLI_STAGING="$SUPPORT/.qiuqiu-companionctl.staging-$STAMP"
AGENT="$HOME/Library/LaunchAgents/com.oldking.qiuqiu-companion.plist"
OLD_HEALTH_AGENT="$HOME/Library/LaunchAgents/com.oldking.qiuqiu-health.plist"
UID_VALUE=$(/usr/bin/id -u)
ATLAS_SHA="53b279c2985dabec34138272b376a6d3a5d3ee553ec8c934c4e71eb8c220b893"
ROLLBACK_NEEDED=0
RECOVERY_FAILED=0
LOCK_HELD=0

clear_download_quarantine_if_needed() {
  local target="$1"
  local attributes
  # Only touch the verified app copied from this installer package. A browser
  # download can attach com.apple.quarantine to the bundle and its executable;
  # leaving it in place makes LaunchServices translocate the app to a temporary
  # path, which breaks the installer's ready check. The user has already
  # explicitly opened this installer in Finder before reaching this point.
  attributes=$(/usr/bin/xattr -lr "$target" 2>/dev/null || true)
  if [[ "$attributes" == *com.apple.quarantine* ]]; then
    print "检测到下载隔离标记；仅对包内球球应用移除该标记，避免 macOS 临时运行。"
    /usr/bin/xattr -dr com.apple.quarantine "$target" || {
      print -u2 "无法移除球球应用的下载隔离标记；未开始替换。"
      return 1
    }
  fi
}

release_migration_lock() {
  if [[ "$LOCK_HELD" == 1 && -d "$LOCK_DIR" ]]; then
    local owner=""
    [[ -f "$LOCK_DIR/pid" ]] && owner="$(<"$LOCK_DIR/pid")"
    if [[ -z "$owner" || "$owner" == "$$" ]]; then
      /bin/rm -f "$LOCK_DIR/pid" "$LOCK_DIR/operation"
      /bin/rmdir "$LOCK_DIR" 2>/dev/null || true
      LOCK_HELD=0
    fi
  fi
}

acquire_migration_lock() {
  local owner operation
  if /bin/mkdir "$LOCK_DIR" 2>/dev/null; then
    LOCK_HELD=1
    print -r -- "$$" > "$LOCK_DIR/pid"
    print -r -- "install" > "$LOCK_DIR/operation"
    /bin/chmod 700 "$LOCK_DIR"
    /bin/chmod 600 "$LOCK_DIR/pid" "$LOCK_DIR/operation"
    return 0
  fi

  owner=""
  operation="unknown"
  [[ -f "$LOCK_DIR/pid" ]] && owner="$(<"$LOCK_DIR/pid")"
  [[ -f "$LOCK_DIR/operation" ]] && operation="$(<"$LOCK_DIR/operation")"
  if [[ "$owner" == <-> ]] && /bin/kill -0 "$owner" 2>/dev/null; then
    print -u2 "另一个球球迁移操作仍在运行（$operation，PID $owner）。"
    return 1
  fi
  if [[ "$owner" == <-> ]]; then
    print -u2 "发现已结束 PID $owner 的残留迁移锁；为避免并发覆盖，未自动接管。"
  else
    print -u2 "迁移锁缺少有效 PID；为避免并发覆盖，未自动接管。"
  fi
  print -u2 "请确认没有安装/回滚进程后，手工将此目录改名并重试：$LOCK_DIR"
  return 1
}

verify_app() {
  local app="$1"
  /usr/bin/plutil -lint "$app/Contents/Info.plist" >/dev/null
  [[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" == "com.oldking.qiuqiu-companion" ]]
  [[ "$(/usr/bin/plutil -extract CFBundleExecutable raw "$app/Contents/Info.plist")" == "QiuqiuCompanion" ]]
  [[ "$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" == "2.0.0" ]]
  [[ "$(/usr/bin/shasum -a 256 "$app/Contents/Resources/qiuqiu-v2.webp" | /usr/bin/awk '{print $1}')" == "$ATLAS_SHA" ]]
  [[ "$(/usr/bin/plutil -extract spriteVersionNumber raw "$app/Contents/Resources/qiuqiu-v2.json")" == "2" ]]
  [[ "$(/usr/bin/plutil -extract spritesheetPath raw "$app/Contents/Resources/qiuqiu-v2.json")" == "qiuqiu-v2.webp" ]]
  local archs=$(/usr/bin/lipo -archs "$app/Contents/MacOS/QiuqiuCompanion")
  [[ "$archs" == *arm64* && "$archs" == *x86_64* ]]
  /usr/bin/codesign --verify --strict "$app"
  "$app/Contents/MacOS/QiuqiuCompanion" --self-test --atlas "$app/Contents/Resources/qiuqiu-v2.webp" >/dev/null
}

verify_legacy_app() {
  local app="$1"
  local info="$app/Contents/Info.plist"
  local version executable_name
  [[ -d "$app" && ! -L "$app" && -f "$info" ]] || return 1
  /usr/bin/plutil -lint "$info" >/dev/null
  [[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$info" 2>/dev/null || true)" == "com.oldking.qiuqiu-companion" ]] || return 1
  version=$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$info" 2>/dev/null || true)
  [[ -n "$version" && "$version" != "2.0.0" ]] || return 1
  executable_name=$(/usr/bin/plutil -extract CFBundleExecutable raw "$info" 2>/dev/null || true)
  [[ -n "$executable_name" && -x "$app/Contents/MacOS/$executable_name" ]] || return 1
  if [[ -d "$app/Contents/_CodeSignature" ]] || /usr/bin/codesign -dv "$app" >/dev/null 2>&1; then
    /usr/bin/codesign --verify --strict "$app"
  fi
}

companion_is_running() {
  local pid executable
  while read -r pid executable; do
    [[ "$executable" == "$APP_EXECUTABLE" ]] && return 0
  done < <(/bin/ps -axo pid=,comm=)
  return 1
}

terminate_companion_processes() {
  local pid executable
  while read -r pid executable; do
    [[ "$executable" == "$APP_EXECUTABLE" ]] || continue
    /bin/kill -TERM "$pid" 2>/dev/null || true
  done < <(/bin/ps -axo pid=,comm=)
}

wait_for_companion_exit() {
  for _ in {1..50}; do
    companion_is_running || return 0
    /bin/sleep 0.1
  done
  return 1
}

wait_for_companion_start() {
  for _ in {1..50}; do
    companion_is_running && return 0
    /bin/sleep 0.1
  done
  return 1
}

wait_for_launch_job_unload() {
  local label="$1"
  for _ in {1..100}; do
    if ! /bin/launchctl print "gui/$UID_VALUE/$label" >/dev/null 2>&1; then
      return 0
    fi
    /bin/sleep 0.1
  done
  return 1
}

preserve_failed_path() {
  local target="$1"
  local failed="$2"
  if [[ -e "$target" || -L "$target" ]]; then
    /bin/mv "$target" "$failed" 2>/dev/null || RECOVERY_FAILED=1
  fi
}

copy_file_atomic() {
  local source="$1"
  local destination="$2"
  local temporary="$destination.tmp-$STAMP"
  /bin/cp "$source" "$temporary"
  /bin/mv "$temporary" "$destination"
}

copy_directory_atomic() {
  local source="$1"
  local destination="$2"
  local temporary="$destination.tmp-$STAMP"
  /usr/bin/ditto "$source" "$temporary"
  /bin/mv "$temporary" "$destination"
}

restore_original_file() {
  local marker="$1"
  local live="$2"
  local pre_swap="$3"
  local snapshot="$4"
  local target="$5"
  local failed="$6"
  local source=""

  if [[ -f "$marker" && ! -f "$BACKUP/originals-captured" && -f "$target" && ! -f "$live" ]]; then
    return 0
  fi
  preserve_failed_path "$target" "$failed"
  [[ -f "$marker" ]] || return 0
  if [[ -f "$live" ]]; then
    source="$live"
  elif [[ -n "$pre_swap" && -f "$pre_swap" ]]; then
    source="$pre_swap"
  elif [[ -f "$snapshot" ]]; then
    source="$snapshot"
  else
    RECOVERY_FAILED=1
    return 0
  fi
  copy_file_atomic "$source" "$target" 2>/dev/null || RECOVERY_FAILED=1
}

restore_original_directory() {
  local marker="$1"
  local live="$2"
  local pre_swap="$3"
  local snapshot="$4"
  local target="$5"
  local failed="$6"
  local source=""

  if [[ -f "$marker" && ! -f "$BACKUP/originals-captured" && -d "$target" && ! -d "$live" ]]; then
    return 0
  fi
  preserve_failed_path "$target" "$failed"
  [[ -f "$marker" ]] || return 0
  if [[ -d "$live" ]]; then
    source="$live"
  elif [[ -n "$pre_swap" && -d "$pre_swap" ]]; then
    source="$pre_swap"
  elif [[ -d "$snapshot" ]]; then
    source="$snapshot"
  else
    RECOVERY_FAILED=1
    return 0
  fi
  copy_directory_atomic "$source" "$target" 2>/dev/null || RECOVERY_FAILED=1
}

restore_service_state() {
  local marker="$1"
  local loaded_marker="$2"
  local live="$3"
  local snapshot="$4"
  local target="$5"
  local label="$6"
  local failed="$7"
  restore_original_file "$marker" "$live" "" "$snapshot" "$target" "$failed"
  if [[ -f "$loaded_marker" ]]; then
    if ! /bin/launchctl print "gui/$UID_VALUE/$label" >/dev/null 2>&1; then
      /bin/launchctl bootstrap "gui/$UID_VALUE" "$target" 2>/dev/null || RECOVERY_FAILED=1
    fi
    /bin/launchctl print "gui/$UID_VALUE/$label" >/dev/null 2>&1 || RECOVERY_FAILED=1
  elif [[ -f "$marker" ]] && /bin/launchctl print "gui/$UID_VALUE/$label" >/dev/null 2>&1; then
    /bin/launchctl bootout "gui/$UID_VALUE/$label" 2>/dev/null || RECOVERY_FAILED=1
    wait_for_launch_job_unload "$label" || RECOVERY_FAILED=1
  fi
}

cleanup_uncommitted() {
  [[ -d "$STAGING" ]] && /usr/bin/find "$STAGING" -depth -delete 2>/dev/null || true
  [[ -f "$CLI_STAGING" ]] && /usr/bin/find "$CLI_STAGING" -delete 2>/dev/null || true
  [[ -d "$BACKUP_INCOMPLETE" ]] && /usr/bin/find "$BACKUP_INCOMPLETE" -depth -delete 2>/dev/null || true
}

rollback() {
  local exit_code=$?
  trap - ERR INT TERM
  if [[ "$ROLLBACK_NEEDED" != 1 ]]; then
    cleanup_uncommitted
    exit "$exit_code"
  fi

  print -u2 "安装未完成，正在恢复安装前状态……"
  if [[ ! -f "$BACKUP/originals-captured" ]]; then
    # A power loss can land after an original was moved into its captured-live
    # path but before originals-captured was published. Treat only validated,
    # transaction-owned capture paths as evidence that the item originally
    # existed; never infer an original from app/CLI staging.
    if [[ ! -f "$BACKUP/.had-app" && (-e "$BACKUP/replaced-live-球球陪伴.app" || -L "$BACKUP/replaced-live-球球陪伴.app") ]]; then
      if verify_legacy_app "$BACKUP/replaced-live-球球陪伴.app"; then
        /usr/bin/touch "$BACKUP/.had-app"
      else
        RECOVERY_FAILED=1
      fi
    fi
    if [[ ! -f "$BACKUP/.had-cli" && (-e "$BACKUP/replaced-live-qiuqiu-companionctl" || -L "$BACKUP/replaced-live-qiuqiu-companionctl") ]]; then
      if [[ -f "$BACKUP/replaced-live-qiuqiu-companionctl" && ! -L "$BACKUP/replaced-live-qiuqiu-companionctl" ]]; then
        /usr/bin/touch "$BACKUP/.had-cli"
      else
        RECOVERY_FAILED=1
      fi
    fi
    if [[ ! -f "$BACKUP/.had-agent" && (-e "$BACKUP/com.oldking.qiuqiu-companion.plist.disabled-live" || -L "$BACKUP/com.oldking.qiuqiu-companion.plist.disabled-live") ]]; then
      if [[ -f "$BACKUP/com.oldking.qiuqiu-companion.plist.disabled-live" && ! -L "$BACKUP/com.oldking.qiuqiu-companion.plist.disabled-live" ]] &&
         /usr/bin/plutil -lint "$BACKUP/com.oldking.qiuqiu-companion.plist.disabled-live" >/dev/null 2>&1 &&
         [[ "$(/usr/bin/plutil -extract Label raw "$BACKUP/com.oldking.qiuqiu-companion.plist.disabled-live" 2>/dev/null || true)" == "com.oldking.qiuqiu-companion" ]]; then
        /usr/bin/touch "$BACKUP/.had-agent"
        if /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-companion" >/dev/null 2>&1; then /usr/bin/touch "$BACKUP/.agent-was-loaded"; fi
      else
        RECOVERY_FAILED=1
      fi
    fi
    if [[ ! -f "$BACKUP/.had-health-agent" && (-e "$BACKUP/com.oldking.qiuqiu-health.plist.disabled-live" || -L "$BACKUP/com.oldking.qiuqiu-health.plist.disabled-live") ]]; then
      if [[ -f "$BACKUP/com.oldking.qiuqiu-health.plist.disabled-live" && ! -L "$BACKUP/com.oldking.qiuqiu-health.plist.disabled-live" ]] &&
         /usr/bin/plutil -lint "$BACKUP/com.oldking.qiuqiu-health.plist.disabled-live" >/dev/null 2>&1 &&
         [[ "$(/usr/bin/plutil -extract Label raw "$BACKUP/com.oldking.qiuqiu-health.plist.disabled-live" 2>/dev/null || true)" == "com.oldking.qiuqiu-health" ]]; then
        /usr/bin/touch "$BACKUP/.had-health-agent"
        if /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-health" >/dev/null 2>&1; then /usr/bin/touch "$BACKUP/.health-agent-was-loaded"; fi
      else
        RECOVERY_FAILED=1
      fi
    fi
    if [[ ! -f "$BACKUP/.had-app" && -d "$APP_TARGET" ]]; then
      if verify_legacy_app "$APP_TARGET"; then /usr/bin/touch "$BACKUP/.had-app"; else RECOVERY_FAILED=1; fi
    fi
    [[ ! -f "$BACKUP/.had-cli" && -f "$CLI_TARGET" ]] && /usr/bin/touch "$BACKUP/.had-cli"
    if [[ ! -f "$BACKUP/.had-agent" && -f "$AGENT" ]]; then
      /usr/bin/plutil -lint "$AGENT" >/dev/null 2>&1 || RECOVERY_FAILED=1
      if [[ "$(/usr/bin/plutil -extract Label raw "$AGENT" 2>/dev/null || true)" == "com.oldking.qiuqiu-companion" ]]; then
        /usr/bin/touch "$BACKUP/.had-agent"
        if /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-companion" >/dev/null 2>&1; then /usr/bin/touch "$BACKUP/.agent-was-loaded"; fi
      else
        RECOVERY_FAILED=1
      fi
    fi
    if [[ ! -f "$BACKUP/.had-health-agent" && -f "$OLD_HEALTH_AGENT" ]]; then
      /usr/bin/plutil -lint "$OLD_HEALTH_AGENT" >/dev/null 2>&1 || RECOVERY_FAILED=1
      if [[ "$(/usr/bin/plutil -extract Label raw "$OLD_HEALTH_AGENT" 2>/dev/null || true)" == "com.oldking.qiuqiu-health" ]]; then
        /usr/bin/touch "$BACKUP/.had-health-agent"
        if /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-health" >/dev/null 2>&1; then /usr/bin/touch "$BACKUP/.health-agent-was-loaded"; fi
      else
        RECOVERY_FAILED=1
      fi
    fi
    [[ -f "$STATUS" ]] && /usr/bin/touch "$BACKUP/.had-status"
    [[ -f "$STATE_V1" ]] && /usr/bin/touch "$BACKUP/.had-state-v1"
    [[ -f "$STATE_V2" ]] && /usr/bin/touch "$BACKUP/.had-state-v2"
    [[ -d "$COMMANDS" ]] && /usr/bin/touch "$BACKUP/.had-commands"
    [[ -f "$MIGRATE_MARKER" ]] && /usr/bin/touch "$BACKUP/.had-migrate-marker"
  fi
  if [[ "$RECOVERY_FAILED" != 0 ]]; then
    print -u2 "实时路径出现无法验证的新应用或启动服务；未自动覆盖，请手动检查后回滚。"
    [[ "$exit_code" == 0 ]] && exit_code=1
    exit "$exit_code"
  fi
  local unregister_executable=""
  if [[ -x "$APP_TARGET/Contents/MacOS/QiuqiuCompanion" ]] &&
     [[ "$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$APP_TARGET/Contents/Info.plist" 2>/dev/null || true)" == "2.0.0" ]]; then
    unregister_executable="$APP_TARGET/Contents/MacOS/QiuqiuCompanion"
  fi
  if [[ -f "$BACKUP/.had-agent" ]] && /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-companion" >/dev/null 2>&1; then
    /bin/launchctl bootout "gui/$UID_VALUE/com.oldking.qiuqiu-companion" 2>/dev/null || RECOVERY_FAILED=1
  fi
  if [[ -f "$BACKUP/.had-health-agent" ]] && /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-health" >/dev/null 2>&1; then
    /bin/launchctl bootout "gui/$UID_VALUE/com.oldking.qiuqiu-health" 2>/dev/null || RECOVERY_FAILED=1
  fi
  terminate_companion_processes
  wait_for_companion_exit || RECOVERY_FAILED=1
  if [[ -n "$unregister_executable" ]]; then
    if "$unregister_executable" --unregister-login-item >/dev/null 2>&1; then
      /usr/bin/touch "$BACKUP/smappservice-unregistered"
    else
      RECOVERY_FAILED=1
    fi
  fi
  wait_for_launch_job_unload "com.oldking.qiuqiu-companion" || RECOVERY_FAILED=1
  wait_for_launch_job_unload "com.oldking.qiuqiu-health" || RECOVERY_FAILED=1

  if [[ "$RECOVERY_FAILED" != 0 ]]; then
    [[ -d "$STAGING" ]] && /bin/mv "$STAGING" "$BACKUP/failed-new-app-staging" 2>/dev/null || true
    [[ -f "$CLI_STAGING" ]] && /bin/mv "$CLI_STAGING" "$BACKUP/failed-new-cli-staging" 2>/dev/null || true
    print -u2 "自动恢复在注销登录项或停止旧服务/进程时失败；当前应用与不可变备份均已保留。"
    print -u2 "请运行回滚器重试：$BACKUP"
    [[ "$exit_code" == 0 ]] && exit_code=1
    exit "$exit_code"
  fi

  restore_original_directory \
    "$BACKUP/.had-app" \
    "$BACKUP/replaced-live-球球陪伴.app" \
    "" \
    "$BACKUP/球球陪伴.app" \
    "$APP_TARGET" \
    "$BACKUP/failed-v2.app"
  restore_original_file \
    "$BACKUP/.had-cli" \
    "$BACKUP/replaced-live-qiuqiu-companionctl" \
    "" \
    "$BACKUP/qiuqiu-companionctl" \
    "$CLI_TARGET" \
    "$BACKUP/failed-v2-qiuqiu-companionctl"
  restore_original_file \
    "$BACKUP/.had-status" \
    "$BACKUP/replaced-live-status.json" \
    "$BACKUP/pre-swap-status.json" \
    "$BACKUP/status.json" \
    "$STATUS" \
    "$BACKUP/failed-v2-status.json"
  restore_original_file \
    "$BACKUP/.had-state-v1" \
    "$BACKUP/replaced-live-state-v1.json" \
    "$BACKUP/pre-swap-state-v1.json" \
    "$BACKUP/state.json" \
    "$STATE_V1" \
    "$BACKUP/failed-v2-state-v1.json"
  restore_original_file \
    "$BACKUP/.had-state-v2" \
    "$BACKUP/replaced-live-state-v2.json" \
    "$BACKUP/pre-swap-state-v2.json" \
    "$BACKUP/state-v2.json" \
    "$STATE_V2" \
    "$BACKUP/failed-v2-state-v2.json"
  restore_original_directory \
    "$BACKUP/.had-commands" \
    "$BACKUP/replaced-live-Commands" \
    "$BACKUP/pre-swap-Commands" \
    "$BACKUP/Commands" \
    "$COMMANDS" \
    "$BACKUP/failed-v2-Commands"
  restore_original_file \
    "$BACKUP/.had-migrate-marker" \
    "$BACKUP/replaced-live-migrate-login-item" \
    "$BACKUP/pre-swap-migrate-login-item" \
    "$BACKUP/migrate-login-item" \
    "$MIGRATE_MARKER" \
    "$BACKUP/failed-v2-migrate-login-item"

  if [[ "$RECOVERY_FAILED" != 0 ]]; then
    print -u2 "自动恢复文件阶段未完整完成；旧服务保持停止，等待手动回滚续跑。"
    print -u2 "请运行回滚器重试：$BACKUP"
    [[ "$exit_code" == 0 ]] && exit_code=1
    exit "$exit_code"
  fi

  restore_service_state \
    "$BACKUP/.had-agent" \
    "$BACKUP/.agent-was-loaded" \
    "$BACKUP/com.oldking.qiuqiu-companion.plist.disabled-live" \
    "$BACKUP/com.oldking.qiuqiu-companion.plist" \
    "$AGENT" \
    "com.oldking.qiuqiu-companion" \
    "$BACKUP/failed-v2-companion.plist"
  restore_service_state \
    "$BACKUP/.had-health-agent" \
    "$BACKUP/.health-agent-was-loaded" \
    "$BACKUP/com.oldking.qiuqiu-health.plist.disabled-live" \
    "$BACKUP/com.oldking.qiuqiu-health.plist" \
    "$OLD_HEALTH_AGENT" \
    "com.oldking.qiuqiu-health" \
    "$BACKUP/failed-v2-health.plist"

  if [[ -f "$BACKUP/.app-was-running" && -d "$APP_TARGET" ]]; then
    if [[ -f "$BACKUP/.agent-was-loaded" ]]; then
      wait_for_companion_start || RECOVERY_FAILED=1
    else
      /usr/bin/open "$APP_TARGET" 2>/dev/null || RECOVERY_FAILED=1
      wait_for_companion_start || RECOVERY_FAILED=1
    fi
  fi
  [[ -d "$STAGING" ]] && /bin/mv "$STAGING" "$BACKUP/failed-new-app-staging" 2>/dev/null || true
  [[ -f "$CLI_STAGING" ]] && /bin/mv "$CLI_STAGING" "$BACKUP/failed-new-cli-staging" 2>/dev/null || true

  if [[ "$RECOVERY_FAILED" == 0 ]]; then
    [[ -f "$BACKUP/install-complete" ]] && /bin/mv "$BACKUP/install-complete" "$BACKUP/install-complete.auto-rolled-back" 2>/dev/null || true
    /usr/bin/touch "$BACKUP/auto-rollback-complete" "$BACKUP/rollback-complete"
    print -u2 "安装前状态已恢复。失败现场保留于：$BACKUP"
  else
    print -u2 "自动恢复未能完整完成；请保留备份并运行回滚器重试：$BACKUP"
  fi
  [[ "$exit_code" == 0 ]] && exit_code=1
  exit "$exit_code"
}
trap rollback ERR INT TERM

/bin/mkdir -p "$SUPPORT" "$BACKUP_ROOT"
/bin/chmod 700 "$SUPPORT" "$BACKUP_ROOT"
trap release_migration_lock EXIT
acquire_migration_lock

# Never start a second migration on top of an install or rollback that did not
# reach rollback-complete. The shared lock proves the earlier process is gone.
INTERRUPTED_BACKUP=""
for candidate in "$BACKUP_ROOT"/v2-migration-*(N/); do
  if [[ -f "$candidate/snapshot-complete" && -f "$candidate/swap-started" && ! -f "$candidate/rollback-complete" ]]; then
    INTERRUPTED_BACKUP="$candidate"
    break
  fi
done
if [[ -n "$INTERRUPTED_BACKUP" ]]; then
  print -u2 "发现尚未回滚完成的球球 2.0 迁移：$INTERRUPTED_BACKUP"
  print -u2 "请先运行同一安装包中的 rollback-local.sh。"
  exit 4
fi

# A completed 2.0 install is not an in-place updater. This avoids unregistering
# an already-valid SMAppService item and directs interrupted migrations to the
# resumable rollback path.
if [[ -d "$APP_TARGET" ]] &&
   [[ "$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$APP_TARGET/Contents/Info.plist" 2>/dev/null || true)" == "2.0.0" ]]; then
  print -u2 "球球 2.0 已安装；如上次迁移中断，请先运行回滚器。"
  exit 3
fi
if [[ -e "$APP_TARGET" || -L "$APP_TARGET" ]]; then
  verify_legacy_app "$APP_TARGET" || {
    print -u2 "现有“球球陪伴.app”不是可验证的旧版球球；未覆盖。"
    exit 1
  }
fi

# The independent 2.0 pet must not coexist with Codex's original avatar overlay.
# Do not rewrite Codex internal state or interrupt a running task; ask the user to
# close it in Codex and rerun this installer.
CODEX_STATE="$HOME/.codex/.codex-global-state.json"
if [[ -f "$CODEX_STATE" ]] &&
   [[ "$(/usr/bin/plutil -extract electron-avatar-overlay-open raw "$CODEX_STATE" 2>/dev/null || true)" == "true" ]]; then
  print -u2 "请先在 Codex 中关闭原桌宠浮层，再重新运行安装器。"
  print -u2 "球球 2.0 是独立桌宠；安装器不会修改 Codex 内部配置或强制退出 Codex。"
  exit 2
fi

if [[ -d "$ROOT/Payload/球球陪伴.app" ]]; then
  APP_SOURCE="$ROOT/Payload/球球陪伴.app"
elif [[ -x "$ROOT/build-app.sh" ]]; then
  "$ROOT/build-app.sh"
  APP_SOURCE="$ROOT/build/球球陪伴.app"
else
  print -u2 "安装包不完整：缺少球球 2.0 应用。"
  exit 1
fi
TOOLS_ROOT="$ROOT/Tools"
[[ -d "$APP_SOURCE" && -x "$APP_SOURCE/Contents/MacOS/QiuqiuCompanion" ]] || { print -u2 "安装包不完整：缺少球球 2.0 应用。"; exit 1; }
[[ -x "$TOOLS_ROOT/qiuqiu-companionctl" ]] || { print -u2 "安装包不完整：缺少控制工具。"; exit 1; }

clear_download_quarantine_if_needed "$APP_SOURCE"

for protected_path in "$CLI_TARGET" "$AGENT" "$OLD_HEALTH_AGENT" "$STATUS" "$STATE_V1" "$STATE_V2" "$COMMANDS" "$MIGRATE_MARKER"; do
  if [[ -L "$protected_path" ]]; then
    print -u2 "迁移目标不能是符号链接；未开始替换：$protected_path"
    exit 1
  fi
done

verify_app "$APP_SOURCE"
/bin/mkdir -p "$HOME/Applications" "$HOME/.local/bin" "$HOME/Library/LaunchAgents" "$BACKUP_INCOMPLETE"
/bin/chmod 700 "$SUPPORT" "$BACKUP_ROOT" "$BACKUP_INCOMPLETE"
/usr/bin/ditto "$APP_SOURCE" "$STAGING"
clear_download_quarantine_if_needed "$STAGING"
verify_app "$STAGING"
/bin/cp "$TOOLS_ROOT/qiuqiu-companionctl" "$CLI_STAGING"
/bin/chmod 700 "$CLI_STAGING"

# A loaded legacy job without its expected plist cannot be snapshotted or
# restored reliably. Stop before creating a migration journal in that state.
COMPANION_JOB_LOADED=0
HEALTH_JOB_LOADED=0
if /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-companion" >/dev/null 2>&1; then
  COMPANION_JOB_LOADED=1
fi
if /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-health" >/dev/null 2>&1; then
  HEALTH_JOB_LOADED=1
fi
if [[ "$COMPANION_JOB_LOADED" == 1 && ! -f "$AGENT" ]]; then
  print -u2 "检测到已加载但缺少 plist 的旧 companion 服务；未开始替换。"
  false
fi
if [[ "$HEALTH_JOB_LOADED" == 1 && ! -f "$OLD_HEALTH_AGENT" ]]; then
  print -u2 "检测到已加载但缺少 plist 的旧 health 服务；未开始替换。"
  false
fi
if [[ -f "$AGENT" ]]; then
  /usr/bin/plutil -lint "$AGENT" >/dev/null
  [[ "$(/usr/bin/plutil -extract Label raw "$AGENT" 2>/dev/null || true)" == "com.oldking.qiuqiu-companion" ]] || {
    print -u2 "旧 companion LaunchAgent 的 Label 不匹配；未开始替换。"
    false
  }
fi
if [[ -f "$OLD_HEALTH_AGENT" ]]; then
  /usr/bin/plutil -lint "$OLD_HEALTH_AGENT" >/dev/null
  [[ "$(/usr/bin/plutil -extract Label raw "$OLD_HEALTH_AGENT" 2>/dev/null || true)" == "com.oldking.qiuqiu-health" ]] || {
    print -u2 "旧 health LaunchAgent 的 Label 不匹配；未开始替换。"
    false
  }
fi

# Build a complete snapshot under an incomplete name. It does not become a
# crash-recovery candidate until snapshot-complete and swap-started both exist.
if [[ -d "$APP_TARGET" ]]; then
  /usr/bin/touch "$BACKUP_INCOMPLETE/.had-app"
  /usr/bin/ditto "$APP_TARGET" "$BACKUP_INCOMPLETE/球球陪伴.app"
fi
if companion_is_running; then
  /usr/bin/touch "$BACKUP_INCOMPLETE/.app-was-running"
fi
if [[ -f "$AGENT" ]]; then
  /usr/bin/touch "$BACKUP_INCOMPLETE/.had-agent"
  /bin/cp "$AGENT" "$BACKUP_INCOMPLETE/com.oldking.qiuqiu-companion.plist"
  if [[ "$COMPANION_JOB_LOADED" == 1 ]]; then
    /usr/bin/touch "$BACKUP_INCOMPLETE/.agent-was-loaded"
  fi
fi
if [[ -f "$OLD_HEALTH_AGENT" ]]; then
  /usr/bin/touch "$BACKUP_INCOMPLETE/.had-health-agent"
  /bin/cp "$OLD_HEALTH_AGENT" "$BACKUP_INCOMPLETE/com.oldking.qiuqiu-health.plist"
  if [[ "$HEALTH_JOB_LOADED" == 1 ]]; then
    /usr/bin/touch "$BACKUP_INCOMPLETE/.health-agent-was-loaded"
  fi
fi
if [[ -f "$CLI_TARGET" ]]; then
  /usr/bin/touch "$BACKUP_INCOMPLETE/.had-cli"
  /bin/cp "$CLI_TARGET" "$BACKUP_INCOMPLETE/qiuqiu-companionctl"
fi
if [[ -f "$STATUS" ]]; then
  /usr/bin/touch "$BACKUP_INCOMPLETE/.had-status"
  /bin/cp "$STATUS" "$BACKUP_INCOMPLETE/status.json"
fi
if [[ -f "$STATE_V1" ]]; then
  /usr/bin/touch "$BACKUP_INCOMPLETE/.had-state-v1"
  /bin/cp "$STATE_V1" "$BACKUP_INCOMPLETE/state.json"
fi
if [[ -f "$STATE_V2" ]]; then
  /usr/bin/touch "$BACKUP_INCOMPLETE/.had-state-v2"
  /bin/cp "$STATE_V2" "$BACKUP_INCOMPLETE/state-v2.json"
fi
if [[ -d "$COMMANDS" ]]; then
  /usr/bin/touch "$BACKUP_INCOMPLETE/.had-commands"
  /usr/bin/ditto "$COMMANDS" "$BACKUP_INCOMPLETE/Commands"
fi
if [[ -f "$MIGRATE_MARKER" ]]; then
  /usr/bin/touch "$BACKUP_INCOMPLETE/.had-migrate-marker"
  /bin/cp "$MIGRATE_MARKER" "$BACKUP_INCOMPLETE/migrate-login-item"
fi
if [[ -d "$HOME/.local/share/qiuqiu-health" ]]; then
  /usr/bin/ditto "$HOME/.local/share/qiuqiu-health" "$BACKUP_INCOMPLETE/qiuqiu-health"
fi
/usr/bin/touch "$BACKUP_INCOMPLETE/snapshot-complete"
/bin/mv "$BACKUP_INCOMPLETE" "$BACKUP"

# Capture a second, atomic fallback immediately before publishing swap-started.
# If power is lost before the old process is stopped, rollback prefers these
# copies to the earlier snapshot; originals still present at their live paths
# remain authoritative until originals-captured is published.
if [[ -f "$STATUS" ]]; then
  copy_file_atomic "$STATUS" "$BACKUP/pre-swap-status.json"
  /usr/bin/touch "$BACKUP/.had-status"
fi
if [[ -f "$STATE_V1" ]]; then
  copy_file_atomic "$STATE_V1" "$BACKUP/pre-swap-state-v1.json"
  /usr/bin/touch "$BACKUP/.had-state-v1"
fi
if [[ -f "$STATE_V2" ]]; then
  copy_file_atomic "$STATE_V2" "$BACKUP/pre-swap-state-v2.json"
  /usr/bin/touch "$BACKUP/.had-state-v2"
fi
if [[ -d "$COMMANDS" ]]; then
  copy_directory_atomic "$COMMANDS" "$BACKUP/pre-swap-Commands"
  /usr/bin/touch "$BACKUP/.had-commands"
fi
if [[ -f "$MIGRATE_MARKER" ]]; then
  copy_file_atomic "$MIGRATE_MARKER" "$BACKUP/pre-swap-migrate-login-item"
  /usr/bin/touch "$BACKUP/.had-migrate-marker"
fi
/usr/bin/touch "$BACKUP/pre-swap-complete"

if [[ (-f "$BACKUP/.had-app" && ! -d "$APP_TARGET") || (! -f "$BACKUP/.had-app" && (-e "$APP_TARGET" || -L "$APP_TARGET")) ||
      (-f "$BACKUP/.had-cli" && ! -f "$CLI_TARGET") || (! -f "$BACKUP/.had-cli" && (-e "$CLI_TARGET" || -L "$CLI_TARGET")) ||
      (-f "$BACKUP/.had-agent" && ! -f "$AGENT") || (! -f "$BACKUP/.had-agent" && (-e "$AGENT" || -L "$AGENT")) ||
      (-f "$BACKUP/.had-health-agent" && ! -f "$OLD_HEALTH_AGENT") || (! -f "$BACKUP/.had-health-agent" && (-e "$OLD_HEALTH_AGENT" || -L "$OLD_HEALTH_AGENT")) ]]; then
  print -u2 "应用、CLI 或 LaunchAgent 在快照期间发生变化；未开始替换，请重试。"
  false
fi
if [[ -f "$BACKUP/.had-app" ]]; then verify_legacy_app "$APP_TARGET"; fi
if [[ -f "$BACKUP/.had-agent" ]]; then
  /usr/bin/plutil -lint "$AGENT" >/dev/null
  [[ "$(/usr/bin/plutil -extract Label raw "$AGENT" 2>/dev/null || true)" == "com.oldking.qiuqiu-companion" ]] || false
fi
if [[ -f "$BACKUP/.had-health-agent" ]]; then
  /usr/bin/plutil -lint "$OLD_HEALTH_AGENT" >/dev/null
  [[ "$(/usr/bin/plutil -extract Label raw "$OLD_HEALTH_AGENT" 2>/dev/null || true)" == "com.oldking.qiuqiu-health" ]] || false
fi

COMPANION_JOB_LOADED_NOW=0
HEALTH_JOB_LOADED_NOW=0
if /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-companion" >/dev/null 2>&1; then COMPANION_JOB_LOADED_NOW=1; fi
if /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-health" >/dev/null 2>&1; then HEALTH_JOB_LOADED_NOW=1; fi
if [[ "$COMPANION_JOB_LOADED_NOW" != "$COMPANION_JOB_LOADED" || "$HEALTH_JOB_LOADED_NOW" != "$HEALTH_JOB_LOADED" ]]; then
  print -u2 "旧启动服务状态在快照期间发生变化；未开始替换，请重试。"
  false
fi

/usr/bin/touch "$BACKUP/swap-started"
ROLLBACK_NEEDED=1
/bin/chmod 600 "$BACKUP/snapshot-complete" "$BACKUP/pre-swap-complete" "$BACKUP/swap-started"

if [[ -f "$BACKUP/.agent-was-loaded" ]]; then
  /bin/launchctl bootout "gui/$UID_VALUE/com.oldking.qiuqiu-companion"
fi
if [[ -f "$BACKUP/.health-agent-was-loaded" ]]; then
  /bin/launchctl bootout "gui/$UID_VALUE/com.oldking.qiuqiu-health"
fi
if ! wait_for_launch_job_unload "com.oldking.qiuqiu-companion"; then
  print -u2 "旧 companion 服务未能完全停止。"
  false
fi
if ! wait_for_launch_job_unload "com.oldking.qiuqiu-health"; then
  print -u2 "旧 health 服务未能完全停止。"
  false
fi
terminate_companion_processes
wait_for_companion_exit

# Refresh mutable originals after the old process has stopped. These live copies
# are preferred over the earlier snapshot by both automatic and manual rollback.
if [[ -f "$STATUS" ]]; then /usr/bin/touch "$BACKUP/.had-status"; /bin/mv "$STATUS" "$BACKUP/replaced-live-status.json"; fi
if [[ -f "$STATE_V1" ]]; then /usr/bin/touch "$BACKUP/.had-state-v1"; copy_file_atomic "$STATE_V1" "$BACKUP/replaced-live-state-v1.json"; fi
if [[ -f "$STATE_V2" ]]; then /usr/bin/touch "$BACKUP/.had-state-v2"; copy_file_atomic "$STATE_V2" "$BACKUP/replaced-live-state-v2.json"; fi
if [[ -d "$COMMANDS" ]]; then /usr/bin/touch "$BACKUP/.had-commands"; /bin/mv "$COMMANDS" "$BACKUP/replaced-live-Commands"; fi
if [[ -f "$MIGRATE_MARKER" ]]; then /usr/bin/touch "$BACKUP/.had-migrate-marker"; /bin/mv "$MIGRATE_MARKER" "$BACKUP/replaced-live-migrate-login-item"; fi

[[ -f "$AGENT" ]] && /bin/mv "$AGENT" "$BACKUP/com.oldking.qiuqiu-companion.plist.disabled-live"
[[ -f "$OLD_HEALTH_AGENT" ]] && /bin/mv "$OLD_HEALTH_AGENT" "$BACKUP/com.oldking.qiuqiu-health.plist.disabled-live"
[[ -d "$APP_TARGET" ]] && /bin/mv "$APP_TARGET" "$BACKUP/replaced-live-球球陪伴.app"
[[ -f "$CLI_TARGET" ]] && /bin/mv "$CLI_TARGET" "$BACKUP/replaced-live-qiuqiu-companionctl"
/usr/bin/touch "$BACKUP/originals-captured"
/bin/chmod 600 "$BACKUP/originals-captured"
/bin/mv "$STAGING" "$APP_TARGET"
/bin/mv "$CLI_STAGING" "$CLI_TARGET"
clear_download_quarantine_if_needed "$APP_TARGET"
/bin/chmod 700 "$CLI_TARGET"
/bin/mkdir -p "$COMMANDS"
/bin/chmod 700 "$COMMANDS"

# Preserve login startup when either legacy companion service was actually loaded.
if [[ -f "$BACKUP/.agent-was-loaded" || -f "$BACKUP/.health-agent-was-loaded" ]]; then
  /usr/bin/touch "$MIGRATE_MARKER"
  /bin/chmod 600 "$MIGRATE_MARKER"
fi
/usr/bin/touch "$BACKUP/v2-app-launched"
/usr/bin/open "$APP_TARGET"

READY=0
for _ in {1..60}; do
  if [[ -f "$STATUS" ]] &&
     [[ "$(/usr/bin/plutil -extract schemaVersion raw "$STATUS" 2>/dev/null || true)" == "2" ]] &&
     [[ "$(/usr/bin/plutil -extract appVersion raw "$STATUS" 2>/dev/null || true)" == "2.0.0" ]] &&
     [[ "$(/usr/bin/plutil -extract ready raw "$STATUS" 2>/dev/null || true)" == "true" ]]; then
    READY_PID=$(/usr/bin/plutil -extract processID raw "$STATUS" 2>/dev/null || true)
    READY_EXECUTABLE=$(/bin/ps -p "$READY_PID" -o comm= 2>/dev/null || true)
    [[ "$READY_EXECUTABLE" == "$APP_EXECUTABLE" ]] || { /bin/sleep 0.25; continue; }
    if [[ -f "$BACKUP/.agent-was-loaded" || -f "$BACKUP/.health-agent-was-loaded" ]]; then
      LOGIN_STATE=$(/usr/bin/plutil -extract loginItem raw "$STATUS" 2>/dev/null || true)
      [[ "$LOGIN_STATE" == "enabled" || "$LOGIN_STATE" == "requiresApproval" ]] || { /bin/sleep 0.25; continue; }
    fi
    READY=1
    break
  fi
  /bin/sleep 0.25
done
[[ "$READY" == 1 ]] || { print -u2 "球球 2.0 启动或登录项迁移检查超时"; false; }

/usr/bin/touch "$BACKUP/install-complete"
/bin/chmod 600 "$BACKUP/install-complete"
ROLLBACK_NEEDED=0
trap - ERR INT TERM
print "球球桌面宠物 2.0 已安装：$APP_TARGET"
print "旧应用、状态、CLI 和启动服务已备份：$BACKUP"
print "如登录启动显示“待允许”，请在 系统设置 → 通用 → 登录项 中允许球球。"
