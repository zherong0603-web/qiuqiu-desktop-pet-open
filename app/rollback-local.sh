#!/bin/zsh
set -euo pipefail
umask 077

ROOT=${0:A:h}
SUPPORT="$HOME/Library/Application Support/QiuqiuCompanion"
BACKUP_ROOT="$SUPPORT/Backups"
APP_TARGET="$HOME/Applications/球球陪伴.app"
APP_EXECUTABLE="$APP_TARGET/Contents/MacOS/QiuqiuCompanion"
CLI_TARGET="$HOME/.local/bin/qiuqiu-companionctl"
STATUS="$SUPPORT/status.json"
STATE_V1="$SUPPORT/state.json"
STATE_V2="$SUPPORT/state-v2.json"
COMMANDS="$SUPPORT/Commands"
MIGRATE_MARKER="$SUPPORT/migrate-login-item"
AGENT="$HOME/Library/LaunchAgents/com.oldking.qiuqiu-companion.plist"
OLD_HEALTH_AGENT="$HOME/Library/LaunchAgents/com.oldking.qiuqiu-health.plist"
UID_VALUE=$(/usr/bin/id -u)
STAMP="$(/bin/date +%Y%m%d-%H%M%S)-$$"
LOCK_DIR="$SUPPORT/.v2-migration.lock"
ATLAS_SHA="53b279c2985dabec34138272b376a6d3a5d3ee553ec8c934c4e71eb8c220b893"
ROLLBACK_MUTATING=0
LOCK_HELD=0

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
    print -r -- "rollback" > "$LOCK_DIR/operation"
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

rollback_error() {
  local exit_code=$?
  trap - ERR INT TERM
  if [[ "$ROLLBACK_MUTATING" == 1 ]]; then
    print -u2 "回滚尚未完成，现场和 rollback-in-progress 已保留。请重新运行同一回滚器继续。"
  fi
  [[ "$exit_code" == 0 ]] && exit_code=1
  exit "$exit_code"
}
trap rollback_error ERR INT TERM
trap release_migration_lock EXIT

/bin/mkdir -p "$SUPPORT" "$BACKUP_ROOT"
/bin/chmod 700 "$SUPPORT" "$BACKUP_ROOT"
acquire_migration_lock

# Avoid a pipefail/SIGPIPE edge: collect every candidate first, then choose an
# unfinished rollback in preference to the newest untouched migration.
CANDIDATE_LIST="$({ /usr/bin/find "$BACKUP_ROOT" -maxdepth 1 -type d -name 'v2-migration-*' -print 2>/dev/null || true; } | LC_ALL=C /usr/bin/sort -r)"
RESUMABLE=""
ELIGIBLE=""
while IFS= read -r candidate; do
  [[ -n "$candidate" ]] || continue
  [[ -f "$candidate/snapshot-complete" && -f "$candidate/swap-started" && ! -f "$candidate/rollback-complete" ]] || continue
  if [[ -f "$candidate/rollback-in-progress" && -z "$RESUMABLE" ]]; then
    RESUMABLE="$candidate"
  elif [[ -z "$ELIGIBLE" ]]; then
    ELIGIBLE="$candidate"
  fi
done <<< "$CANDIDATE_LIST"
BACKUP="${RESUMABLE:-$ELIGIBLE}"
[[ -n "$BACKUP" && -d "$BACKUP" ]] || { print -u2 "没有找到需要回滚的完整迁移快照。"; exit 1; }

RESUME_STAGE=""
STAGE_CANDIDATE_LIST="$({ /usr/bin/find "$BACKUP" -maxdepth 1 -type d -name '.rollback-stage-*' -print 2>/dev/null || true; } | LC_ALL=C /usr/bin/sort -r)"
while IFS= read -r stage_candidate; do
  [[ -n "$stage_candidate" && -f "$stage_candidate/stage-complete" ]] || continue
  RESUME_STAGE="$stage_candidate"
  break
done <<< "$STAGE_CANDIDATE_LIST"
RESUME_APP=""
RESUME_CLI=""
RESUME_STATUS=""
RESUME_STATE_V1=""
RESUME_STATE_V2=""
RESUME_COMMANDS=""
RESUME_MIGRATE=""
RESUME_AGENT=""
RESUME_HEALTH_AGENT=""
if [[ -n "$RESUME_STAGE" ]]; then
  RESUME_APP="$RESUME_STAGE/球球陪伴.app"
  RESUME_CLI="$RESUME_STAGE/qiuqiu-companionctl"
  RESUME_STATUS="$RESUME_STAGE/status.json"
  RESUME_STATE_V1="$RESUME_STAGE/state.json"
  RESUME_STATE_V2="$RESUME_STAGE/state-v2.json"
  RESUME_COMMANDS="$RESUME_STAGE/Commands"
  RESUME_MIGRATE="$RESUME_STAGE/migrate-login-item"
  RESUME_AGENT="$RESUME_STAGE/com.oldking.qiuqiu-companion.plist"
  RESUME_HEALTH_AGENT="$RESUME_STAGE/com.oldking.qiuqiu-health.plist"
fi

source_file() {
  local candidate
  for candidate in "$@"; do
    if [[ -n "$candidate" && -f "$candidate" ]]; then
      print -r -- "$candidate"
      return 0
    fi
  done
  print -r -- ""
}

source_directory() {
  local candidate
  for candidate in "$@"; do
    if [[ -n "$candidate" && -d "$candidate" ]]; then
      print -r -- "$candidate"
      return 0
    fi
  done
  print -r -- ""
}

validate_json_object() {
  local path="$1"
  /usr/bin/awk '
    BEGIN { found = 0; valid = 0 }
    {
      line = $0
      sub(/^[[:space:]]*/, "", line)
      if (length(line) == 0) next
      found = 1
      valid = substr(line, 1, 1) == "{"
      exit
    }
    END { if (!found || !valid) exit 1 }
  ' "$path" && /usr/bin/plutil -convert json -o /dev/null -- "$path"
}

source_json_file() {
  local candidate
  for candidate in "$@"; do
    [[ -n "$candidate" && -f "$candidate" ]] || continue
    if validate_json_object "$candidate" >/dev/null 2>&1; then
      print -r -- "$candidate"
      return 0
    fi
    print -u2 "忽略损坏的 JSON 备份候选：$candidate"
  done
  print -r -- ""
}

validate_original_app() {
  local app="$1"
  local info="$app/Contents/Info.plist"
  local executable_name executable_path version
  [[ -d "$app" && ! -L "$app" && -f "$info" ]] || return 1
  /usr/bin/plutil -lint "$info" >/dev/null
  [[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$info" 2>/dev/null || true)" == "com.oldking.qiuqiu-companion" ]] || return 1
  version=$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$info" 2>/dev/null || true)
  [[ -n "$version" && "$version" != "2.0.0" ]] || return 1
  executable_name=$(/usr/bin/plutil -extract CFBundleExecutable raw "$info" 2>/dev/null || true)
  [[ -n "$executable_name" ]] || return 1
  executable_path="$app/Contents/MacOS/$executable_name"
  [[ -f "$executable_path" && -x "$executable_path" ]] || return 1
  if [[ -d "$app/Contents/_CodeSignature" ]] || /usr/bin/codesign -dv "$app" >/dev/null 2>&1; then
    /usr/bin/codesign --verify --strict "$app"
  fi
}

validate_agent_plist() {
  local plist="$1"
  local expected_label="$2"
  /usr/bin/plutil -lint "$plist" >/dev/null
  [[ "$(/usr/bin/plutil -extract Label raw "$plist" 2>/dev/null || true)" == "$expected_label" ]]
}

validate_v2_unregister_app() {
  local app="$1"
  local info="$app/Contents/Info.plist"
  [[ -d "$app" && -f "$info" ]] || return 1
  /usr/bin/plutil -lint "$info" >/dev/null
  [[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$info" 2>/dev/null || true)" == "com.oldking.qiuqiu-companion" ]] || return 1
  [[ "$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$info" 2>/dev/null || true)" == "2.0.0" ]] || return 1
  [[ "$(/usr/bin/plutil -extract CFBundleExecutable raw "$info" 2>/dev/null || true)" == "QiuqiuCompanion" ]] || return 1
  [[ -x "$app/Contents/MacOS/QiuqiuCompanion" ]] || return 1
  [[ "$(/usr/bin/shasum -a 256 "$app/Contents/Resources/qiuqiu-v2.webp" 2>/dev/null | /usr/bin/awk '{print $1}')" == "$ATLAS_SHA" ]] || return 1
  [[ "$(/usr/bin/plutil -extract spriteVersionNumber raw "$app/Contents/Resources/qiuqiu-v2.json" 2>/dev/null || true)" == "2" ]] || return 1
  /usr/bin/codesign --verify --strict "$app"
}

source_original_app() {
  local candidate
  for candidate in "$@"; do
    [[ -n "$candidate" && -d "$candidate" ]] || continue
    if validate_original_app "$candidate" >/dev/null 2>&1; then
      print -r -- "$candidate"
      return 0
    fi
    print -u2 "忽略损坏的旧应用备份候选：$candidate"
  done
  print -r -- ""
}

source_agent_plist() {
  local expected_label="$1"
  shift
  local candidate
  for candidate in "$@"; do
    [[ -n "$candidate" && -f "$candidate" ]] || continue
    if validate_agent_plist "$candidate" "$expected_label" >/dev/null 2>&1; then
      print -r -- "$candidate"
      return 0
    fi
    print -u2 "忽略损坏的 LaunchAgent 备份候选：$candidate"
  done
  print -r -- ""
}

find_v2_unregister_executable() {
  local app
  for app in \
    "$APP_TARGET" \
    "$BACKUP/failed-v2.app" \
    "$BACKUP"/rolled-back-v2-*.app(N/) \
    "$ROOT/Payload/球球陪伴.app" \
    "$ROOT/build/球球陪伴.app"; do
    if validate_v2_unregister_app "$app" >/dev/null 2>&1; then
      print -r -- "$app/Contents/MacOS/QiuqiuCompanion"
      return 0
    fi
  done
  print -r -- ""
}

LATE_APP=""
LATE_CLI=""
LATE_AGENT=""
LATE_HEALTH_AGENT=""
LATE_ORIGINAL_CONTEXT=0
CURRENT_VERSION_PRE=$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$APP_TARGET/Contents/Info.plist" 2>/dev/null || true)
if [[ ! -f "$BACKUP/originals-captured" ]]; then
  # Each mv into a captured-live path is atomic, but originals-captured is an
  # aggregate marker published only after all four moves. Normalize the
  # per-item journals from validated capture paths so a power loss in that
  # narrow window cannot turn an original into rolled-back v2 debris.
  if [[ ! -f "$BACKUP/.had-app" && (-e "$BACKUP/replaced-live-球球陪伴.app" || -L "$BACKUP/replaced-live-球球陪伴.app") ]]; then
    validate_original_app "$BACKUP/replaced-live-球球陪伴.app" || { print -u2 "捕获的实时旧应用无法验证。"; exit 1; }
    /usr/bin/touch "$BACKUP/.had-app"
  fi
  if [[ ! -f "$BACKUP/.had-cli" && (-e "$BACKUP/replaced-live-qiuqiu-companionctl" || -L "$BACKUP/replaced-live-qiuqiu-companionctl") ]]; then
    [[ -f "$BACKUP/replaced-live-qiuqiu-companionctl" && ! -L "$BACKUP/replaced-live-qiuqiu-companionctl" ]] || { print -u2 "捕获的实时旧 CLI 无法验证。"; exit 1; }
    /usr/bin/touch "$BACKUP/.had-cli"
  fi
  if [[ ! -f "$BACKUP/.had-agent" && (-e "$BACKUP/com.oldking.qiuqiu-companion.plist.disabled-live" || -L "$BACKUP/com.oldking.qiuqiu-companion.plist.disabled-live") ]]; then
    [[ -f "$BACKUP/com.oldking.qiuqiu-companion.plist.disabled-live" && ! -L "$BACKUP/com.oldking.qiuqiu-companion.plist.disabled-live" ]] &&
      validate_agent_plist "$BACKUP/com.oldking.qiuqiu-companion.plist.disabled-live" "com.oldking.qiuqiu-companion" || { print -u2 "捕获的实时 companion LaunchAgent 无法验证。"; exit 1; }
    /usr/bin/touch "$BACKUP/.had-agent"
    if /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-companion" >/dev/null 2>&1; then /usr/bin/touch "$BACKUP/.agent-was-loaded"; fi
  fi
  if [[ ! -f "$BACKUP/.had-health-agent" && (-e "$BACKUP/com.oldking.qiuqiu-health.plist.disabled-live" || -L "$BACKUP/com.oldking.qiuqiu-health.plist.disabled-live") ]]; then
    [[ -f "$BACKUP/com.oldking.qiuqiu-health.plist.disabled-live" && ! -L "$BACKUP/com.oldking.qiuqiu-health.plist.disabled-live" ]] &&
      validate_agent_plist "$BACKUP/com.oldking.qiuqiu-health.plist.disabled-live" "com.oldking.qiuqiu-health" || { print -u2 "捕获的实时 health LaunchAgent 无法验证。"; exit 1; }
    /usr/bin/touch "$BACKUP/.had-health-agent"
    if /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-health" >/dev/null 2>&1; then /usr/bin/touch "$BACKUP/.health-agent-was-loaded"; fi
  fi
  if [[ -d "$APP_TARGET" && "$CURRENT_VERSION_PRE" != "2.0.0" ]] && validate_original_app "$APP_TARGET"; then
    LATE_ORIGINAL_CONTEXT=1
    LATE_APP="$APP_TARGET"
    /usr/bin/touch "$BACKUP/.had-app"
  elif [[ ! -d "$APP_TARGET" && -f "$BACKUP/.had-app" && -d "$BACKUP/replaced-live-球球陪伴.app" ]] &&
       validate_original_app "$BACKUP/replaced-live-球球陪伴.app"; then
    # The app move precedes the CLI move. Keep recognizing still-live late
    # originals if power was lost between those two captures.
    LATE_ORIGINAL_CONTEXT=1
  elif [[ ! -d "$APP_TARGET" && ! -f "$BACKUP/.had-app" ]]; then
    LATE_ORIGINAL_CONTEXT=1
  fi
fi
if [[ "$LATE_ORIGINAL_CONTEXT" == 1 ]]; then
  if [[ -f "$CLI_TARGET" && ! -L "$CLI_TARGET" ]]; then LATE_CLI="$CLI_TARGET"; /usr/bin/touch "$BACKUP/.had-cli"; fi
  if [[ -f "$AGENT" && ! -L "$AGENT" ]]; then
    validate_agent_plist "$AGENT" "com.oldking.qiuqiu-companion" || { print -u2 "实时 companion LaunchAgent 无法验证。"; exit 1; }
    LATE_AGENT="$AGENT"
    /usr/bin/touch "$BACKUP/.had-agent"
    if /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-companion" >/dev/null 2>&1; then /usr/bin/touch "$BACKUP/.agent-was-loaded"; fi
  fi
  if [[ -f "$OLD_HEALTH_AGENT" && ! -L "$OLD_HEALTH_AGENT" ]]; then
    validate_agent_plist "$OLD_HEALTH_AGENT" "com.oldking.qiuqiu-health" || { print -u2 "实时 health LaunchAgent 无法验证。"; exit 1; }
    LATE_HEALTH_AGENT="$OLD_HEALTH_AGENT"
    /usr/bin/touch "$BACKUP/.had-health-agent"
    if /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-health" >/dev/null 2>&1; then /usr/bin/touch "$BACKUP/.health-agent-was-loaded"; fi
  fi
fi

APP_SOURCE=$(source_original_app "$LATE_APP" "$RESUME_APP" "$BACKUP/replaced-live-球球陪伴.app" "$BACKUP/球球陪伴.app")
CLI_SOURCE=$(source_file "$LATE_CLI" "$RESUME_CLI" "$BACKUP/replaced-live-qiuqiu-companionctl" "$BACKUP/qiuqiu-companionctl")
AGENT_SOURCE=$(source_agent_plist "com.oldking.qiuqiu-companion" "$LATE_AGENT" "$RESUME_AGENT" "$BACKUP/com.oldking.qiuqiu-companion.plist.disabled-live" "$BACKUP/com.oldking.qiuqiu-companion.plist")
HEALTH_AGENT_SOURCE=$(source_agent_plist "com.oldking.qiuqiu-health" "$LATE_HEALTH_AGENT" "$RESUME_HEALTH_AGENT" "$BACKUP/com.oldking.qiuqiu-health.plist.disabled-live" "$BACKUP/com.oldking.qiuqiu-health.plist")

# Normalize journals interrupted between publishing a dynamic live source and
# its .had marker. Source presence is authoritative and never invents content.
if [[ -f "$BACKUP/replaced-live-status.json" || -f "$BACKUP/pre-swap-status.json" ]]; then /usr/bin/touch "$BACKUP/.had-status"; fi
if [[ -f "$BACKUP/replaced-live-state-v1.json" || -f "$BACKUP/pre-swap-state-v1.json" ]]; then /usr/bin/touch "$BACKUP/.had-state-v1"; fi
if [[ -f "$BACKUP/replaced-live-state-v2.json" || -f "$BACKUP/pre-swap-state-v2.json" ]]; then /usr/bin/touch "$BACKUP/.had-state-v2"; fi
if [[ -d "$BACKUP/replaced-live-Commands" || -d "$BACKUP/pre-swap-Commands" ]]; then /usr/bin/touch "$BACKUP/.had-commands"; fi
if [[ -f "$BACKUP/replaced-live-migrate-login-item" || -f "$BACKUP/pre-swap-migrate-login-item" ]]; then /usr/bin/touch "$BACKUP/.had-migrate-marker"; fi

ORIGINAL_VERSION=""
if [[ -f "$BACKUP/.had-app" ]]; then
  [[ -n "$APP_SOURCE" ]] && validate_original_app "$APP_SOURCE" || { print -u2 "备份损坏：旧应用结构、标识、可执行文件或签名无效。"; exit 1; }
  ORIGINAL_VERSION=$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$APP_SOURCE/Contents/Info.plist")
fi

CURRENT_VERSION=""
if [[ -d "$APP_TARGET" ]]; then
  CURRENT_VERSION=$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$APP_TARGET/Contents/Info.plist" 2>/dev/null || true)
  if [[ -f "$BACKUP/.had-app" ]]; then
    [[ "$CURRENT_VERSION" == "2.0.0" || "$CURRENT_VERSION" == "$ORIGINAL_VERSION" ]] || {
      print -u2 "当前应用既不是球球 2.0，也不匹配待恢复版本；已停止以免覆盖。"
      exit 1
    }
    if [[ "$CURRENT_VERSION" == "$ORIGINAL_VERSION" ]]; then
      validate_original_app "$APP_TARGET" || { print -u2 "当前旧应用与版本号匹配，但 bundle 校验失败；已停止以免覆盖。"; exit 1; }
    else
      validate_v2_unregister_app "$APP_TARGET" || { print -u2 "当前应用声称为 2.0，但不是已批准的球球 bundle；已停止以免覆盖。"; exit 1; }
    fi
  else
    [[ "$CURRENT_VERSION" == "2.0.0" ]] && validate_v2_unregister_app "$APP_TARGET" || { print -u2 "当前应用不是已批准的球球 2.0；已停止以免覆盖。"; exit 1; }
  fi
fi

# Before originals-captured, any still-present paths are the latest old-process
# originals. This closes the swap-started-to-live-capture power-loss window.
DIRECT_ORIGINALS=0
if [[ ! -f "$BACKUP/originals-captured" ]]; then
  if [[ -f "$BACKUP/.had-app" && "$CURRENT_VERSION" == "$ORIGINAL_VERSION" ]]; then
    DIRECT_ORIGINALS=1
  elif [[ ! -f "$BACKUP/.had-app" && ! -d "$APP_TARGET" ]]; then
    DIRECT_ORIGINALS=1
  fi
fi
if [[ "$DIRECT_ORIGINALS" == 1 ]]; then
  [[ -f "$STATUS" ]] && /usr/bin/touch "$BACKUP/.had-status"
  [[ -f "$STATE_V1" ]] && /usr/bin/touch "$BACKUP/.had-state-v1"
  [[ -f "$STATE_V2" ]] && /usr/bin/touch "$BACKUP/.had-state-v2"
  [[ -d "$COMMANDS" ]] && /usr/bin/touch "$BACKUP/.had-commands"
  [[ -f "$MIGRATE_MARKER" ]] && /usr/bin/touch "$BACKUP/.had-migrate-marker"
fi
DIRECT_STATUS=""
DIRECT_STATE_V1=""
DIRECT_STATE_V2=""
DIRECT_COMMANDS=""
DIRECT_MIGRATE=""
if [[ "$DIRECT_ORIGINALS" == 1 ]]; then
  DIRECT_STATUS="$STATUS"
  DIRECT_STATE_V1="$STATE_V1"
  DIRECT_STATE_V2="$STATE_V2"
  DIRECT_COMMANDS="$COMMANDS"
  DIRECT_MIGRATE="$MIGRATE_MARKER"
fi

STATUS_SOURCE=$(source_json_file "$BACKUP/replaced-live-status.json" "$DIRECT_STATUS" "$RESUME_STATUS" "$BACKUP/pre-swap-status.json" "$BACKUP/status.json")
STATE_V1_SOURCE=$(source_json_file "$BACKUP/replaced-live-state-v1.json" "$DIRECT_STATE_V1" "$RESUME_STATE_V1" "$BACKUP/pre-swap-state-v1.json" "$BACKUP/state.json")
STATE_V2_SOURCE=$(source_json_file "$BACKUP/replaced-live-state-v2.json" "$DIRECT_STATE_V2" "$RESUME_STATE_V2" "$BACKUP/pre-swap-state-v2.json" "$BACKUP/state-v2.json")
COMMANDS_SOURCE=$(source_directory "$BACKUP/replaced-live-Commands" "$DIRECT_COMMANDS" "$RESUME_COMMANDS" "$BACKUP/pre-swap-Commands" "$BACKUP/Commands")
MIGRATE_SOURCE=$(source_file "$BACKUP/replaced-live-migrate-login-item" "$DIRECT_MIGRATE" "$RESUME_MIGRATE" "$BACKUP/pre-swap-migrate-login-item" "$BACKUP/migrate-login-item")

# Validate every original item promised by the snapshot before touching v2.
[[ ! -f "$BACKUP/.had-cli" || -f "$CLI_SOURCE" ]] || { print -u2 "备份损坏：缺少旧 CLI。"; exit 1; }
[[ ! -f "$BACKUP/.had-status" || -n "$STATUS_SOURCE" ]] || { print -u2 "备份损坏：缺少有效旧 status JSON。"; exit 1; }
[[ ! -f "$BACKUP/.had-state-v1" || -n "$STATE_V1_SOURCE" ]] || { print -u2 "备份损坏：缺少有效 v1 state JSON。"; exit 1; }
[[ ! -f "$BACKUP/.had-state-v2" || -n "$STATE_V2_SOURCE" ]] || { print -u2 "备份损坏：缺少有效原 v2 state JSON。"; exit 1; }
[[ ! -f "$BACKUP/.had-commands" || -d "$COMMANDS_SOURCE" ]] || { print -u2 "备份损坏：缺少旧命令队列。"; exit 1; }
[[ ! -f "$BACKUP/.had-migrate-marker" || -f "$MIGRATE_SOURCE" ]] || { print -u2 "备份损坏：缺少迁移标记。"; exit 1; }
[[ ! -f "$BACKUP/.had-agent" || -f "$AGENT_SOURCE" ]] || { print -u2 "备份损坏：缺少旧 companion LaunchAgent。"; exit 1; }
[[ ! -f "$BACKUP/.had-health-agent" || -f "$HEALTH_AGENT_SOURCE" ]] || { print -u2 "备份损坏：缺少旧 health LaunchAgent。"; exit 1; }
if [[ -f "$BACKUP/.had-agent" ]]; then validate_agent_plist "$AGENT_SOURCE" "com.oldking.qiuqiu-companion" || { print -u2 "备份损坏：旧 companion LaunchAgent 无效。"; exit 1; }; fi
if [[ -f "$BACKUP/.had-health-agent" ]]; then validate_agent_plist "$HEALTH_AGENT_SOURCE" "com.oldking.qiuqiu-health" || { print -u2 "备份损坏：旧 health LaunchAgent 无效。"; exit 1; }; fi

validate_rollback_stage() {
  local stage="$1"
  [[ -d "$stage" && -f "$stage/stage-complete" ]] || return 1
  if [[ -f "$BACKUP/.had-app" ]]; then validate_original_app "$stage/球球陪伴.app" || return 1; fi
  [[ ! -f "$BACKUP/.had-cli" || -f "$stage/qiuqiu-companionctl" ]] || return 1
  if [[ -f "$BACKUP/.had-status" ]]; then validate_json_object "$stage/status.json" || return 1; fi
  if [[ -f "$BACKUP/.had-state-v1" ]]; then validate_json_object "$stage/state.json" || return 1; fi
  if [[ -f "$BACKUP/.had-state-v2" ]]; then validate_json_object "$stage/state-v2.json" || return 1; fi
  [[ ! -f "$BACKUP/.had-commands" || -d "$stage/Commands" ]] || return 1
  [[ ! -f "$BACKUP/.had-migrate-marker" || -f "$stage/migrate-login-item" ]] || return 1
  if [[ -f "$BACKUP/.had-agent" ]]; then validate_agent_plist "$stage/com.oldking.qiuqiu-companion.plist" "com.oldking.qiuqiu-companion" || return 1; fi
  if [[ -f "$BACKUP/.had-health-agent" ]]; then validate_agent_plist "$stage/com.oldking.qiuqiu-health.plist" "com.oldking.qiuqiu-health" || return 1; fi
  return 0
}

# Stage every promised original first. Disk/permission failures occur before any
# installed file or service is changed.
if [[ -n "$RESUME_STAGE" ]] && validate_rollback_stage "$RESUME_STAGE" >/dev/null 2>&1; then
  ROLLBACK_STAGE="$RESUME_STAGE"
else
  ROLLBACK_STAGE="$BACKUP/.rollback-stage-$STAMP"
  /bin/mkdir -p "$ROLLBACK_STAGE"
  /bin/chmod 700 "$ROLLBACK_STAGE"
  if [[ -f "$BACKUP/.had-app" ]]; then /usr/bin/ditto "$APP_SOURCE" "$ROLLBACK_STAGE/球球陪伴.app"; fi
  if [[ -f "$BACKUP/.had-cli" ]]; then /bin/cp "$CLI_SOURCE" "$ROLLBACK_STAGE/qiuqiu-companionctl"; /bin/chmod 700 "$ROLLBACK_STAGE/qiuqiu-companionctl"; fi
  if [[ -f "$BACKUP/.had-status" ]]; then /bin/cp "$STATUS_SOURCE" "$ROLLBACK_STAGE/status.json"; fi
  if [[ -f "$BACKUP/.had-state-v1" ]]; then /bin/cp "$STATE_V1_SOURCE" "$ROLLBACK_STAGE/state.json"; fi
  if [[ -f "$BACKUP/.had-state-v2" ]]; then /bin/cp "$STATE_V2_SOURCE" "$ROLLBACK_STAGE/state-v2.json"; fi
  if [[ -f "$BACKUP/.had-commands" ]]; then /usr/bin/ditto "$COMMANDS_SOURCE" "$ROLLBACK_STAGE/Commands"; fi
  if [[ -f "$BACKUP/.had-migrate-marker" ]]; then /bin/cp "$MIGRATE_SOURCE" "$ROLLBACK_STAGE/migrate-login-item"; fi
  if [[ -f "$BACKUP/.had-agent" ]]; then /bin/cp "$AGENT_SOURCE" "$ROLLBACK_STAGE/com.oldking.qiuqiu-companion.plist"; fi
  if [[ -f "$BACKUP/.had-health-agent" ]]; then /bin/cp "$HEALTH_AGENT_SOURCE" "$ROLLBACK_STAGE/com.oldking.qiuqiu-health.plist"; fi
  /usr/bin/touch "$ROLLBACK_STAGE/stage-complete"
fi
validate_rollback_stage "$ROLLBACK_STAGE" || { print -u2 "回滚 staging 完整性校验失败。"; false; }

NEEDS_UNREGISTER=0
if [[ "$CURRENT_VERSION" == "2.0.0" || -f "$BACKUP/v2-app-launched" || -f "$BACKUP/install-complete" || -d "$BACKUP/failed-v2.app" ]]; then
  NEEDS_UNREGISTER=1
fi
UNREGISTER_EXECUTABLE=""
if [[ "$NEEDS_UNREGISTER" == 1 ]]; then
  UNREGISTER_EXECUTABLE=$(find_v2_unregister_executable)
  [[ -x "$UNREGISTER_EXECUTABLE" ]] || { print -u2 "缺少可用于注销 2.0 登录项的有效应用；尚未修改现有安装。"; false; }
fi
/usr/bin/touch "$BACKUP/rollback-in-progress"
ROLLBACK_MUTATING=1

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

# Stop only legacy jobs represented by a captured plist. This does not confuse a
# v2 SMAppService job with an old LaunchAgent sharing the bundle identifier.
if [[ -f "$BACKUP/.had-agent" ]] && /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-companion" >/dev/null 2>&1; then
  /bin/launchctl bootout "gui/$UID_VALUE/com.oldking.qiuqiu-companion"
fi
if [[ -f "$BACKUP/.had-health-agent" ]] && /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-health" >/dev/null 2>&1; then
  /bin/launchctl bootout "gui/$UID_VALUE/com.oldking.qiuqiu-health"
fi
terminate_companion_processes
wait_for_companion_exit
if [[ "$NEEDS_UNREGISTER" == 1 ]]; then
  "$UNREGISTER_EXECUTABLE" --unregister-login-item >/dev/null
  /usr/bin/touch "$BACKUP/smappservice-unregistered"
fi
if ! wait_for_launch_job_unload "com.oldking.qiuqiu-companion"; then
  print -u2 "companion 服务未能在文件恢复前停止。"
  false
fi
if ! wait_for_launch_job_unload "com.oldking.qiuqiu-health"; then
  print -u2 "health 服务未能在文件恢复前停止。"
  false
fi

refresh_direct_file() {
  local marker="$1"
  local captured="$2"
  local target="$3"
  local staged="$4"
  local kind="$5"
  local temporary="$staged.direct-$STAMP"
  local captured_usable=0
  if [[ -f "$captured" ]]; then
    if [[ "$kind" != "json" ]] || validate_json_object "$captured" >/dev/null 2>&1; then captured_usable=1; fi
  fi
  [[ -f "$marker" && "$captured_usable" == 0 && -f "$target" ]] || return 0
  /bin/cp "$target" "$temporary"
  if [[ "$kind" == "json" ]] && ! validate_json_object "$temporary"; then
    /bin/rm -f "$temporary"
    return 0
  fi
  /bin/mv "$temporary" "$staged"
}

refresh_direct_directory() {
  local marker="$1"
  local captured="$2"
  local target="$3"
  local staged="$4"
  local temporary="$ROLLBACK_STAGE/.Commands-direct-$STAMP"
  local previous="$ROLLBACK_STAGE/.Commands-pre-direct-$STAMP"
  [[ -f "$marker" && ! -d "$captured" && -d "$target" ]] || return 0
  /usr/bin/ditto "$target" "$temporary"
  /bin/mv "$staged" "$previous"
  /bin/mv "$temporary" "$staged"
}

if [[ "$DIRECT_ORIGINALS" == 1 && ! -f "$ROLLBACK_STAGE/direct-refresh-complete" ]]; then
  refresh_direct_file "$BACKUP/.had-status" "$BACKUP/replaced-live-status.json" "$STATUS" "$ROLLBACK_STAGE/status.json" "json"
  refresh_direct_file "$BACKUP/.had-state-v1" "$BACKUP/replaced-live-state-v1.json" "$STATE_V1" "$ROLLBACK_STAGE/state.json" "json"
  refresh_direct_file "$BACKUP/.had-state-v2" "$BACKUP/replaced-live-state-v2.json" "$STATE_V2" "$ROLLBACK_STAGE/state-v2.json" "json"
  refresh_direct_directory "$BACKUP/.had-commands" "$BACKUP/replaced-live-Commands" "$COMMANDS" "$ROLLBACK_STAGE/Commands"
  refresh_direct_file "$BACKUP/.had-migrate-marker" "$BACKUP/replaced-live-migrate-login-item" "$MIGRATE_MARKER" "$ROLLBACK_STAGE/migrate-login-item" "file"
  validate_rollback_stage "$ROLLBACK_STAGE"
  /usr/bin/touch "$ROLLBACK_STAGE/direct-refresh-complete"
fi

restore_file() {
  local marker="$1"
  local staged="$2"
  local target="$3"
  local rolled="$4"
  local temporary="$target.rollback-$STAMP"
  if [[ -f "$marker" ]]; then
    if [[ -f "$target" ]] && /usr/bin/cmp -s "$staged" "$target"; then return 0; fi
    /bin/cp "$staged" "$temporary"
    if [[ -f "$target" || -L "$target" ]]; then
      /bin/cp -p "$target" "$rolled"
    elif [[ -e "$target" ]]; then
      /bin/mv "$target" "$rolled"
    fi
    /bin/mv -f "$temporary" "$target"
  elif [[ -e "$target" || -L "$target" ]]; then
    /bin/mv "$target" "$rolled"
  fi
}

restore_directory() {
  local marker="$1"
  local staged="$2"
  local target="$3"
  local rolled="$4"
  local temporary="$target.rollback-$STAMP"
  if [[ -f "$marker" ]]; then
    if [[ -d "$target" ]] && /usr/bin/diff -rq "$staged" "$target" >/dev/null 2>&1; then return 0; fi
    /usr/bin/ditto "$staged" "$temporary"
    [[ -e "$target" || -L "$target" ]] && /bin/mv "$target" "$rolled"
    /bin/mv "$temporary" "$target"
  elif [[ -e "$target" || -L "$target" ]]; then
    /bin/mv "$target" "$rolled"
  fi
}

# App restoration is version-aware so a crash before the original app was moved
# is already a successful app step, while an unexpected third app is never moved.
if [[ -f "$BACKUP/.had-app" ]]; then
  CURRENT_VERSION=$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$APP_TARGET/Contents/Info.plist" 2>/dev/null || true)
  if [[ ! -d "$APP_TARGET" || "$CURRENT_VERSION" != "$ORIGINAL_VERSION" ]]; then
    APP_RESTORE_TEMP="$HOME/Applications/.球球陪伴.app.rollback-$STAMP"
    [[ ! -d "$APP_TARGET" || "$CURRENT_VERSION" == "2.0.0" ]] || { print -u2 "应用版本在回滚期间发生意外变化。"; false; }
    if [[ -d "$APP_TARGET" ]]; then validate_v2_unregister_app "$APP_TARGET" || { print -u2 "待移除的 2.0 应用校验失败；未覆盖。"; false; }; fi
    /usr/bin/ditto "$ROLLBACK_STAGE/球球陪伴.app" "$APP_RESTORE_TEMP"
    validate_original_app "$APP_RESTORE_TEMP" || { print -u2 "待换入的旧应用校验失败。"; false; }
    [[ -d "$APP_TARGET" ]] && /bin/mv "$APP_TARGET" "$BACKUP/rolled-back-v2-$STAMP.app"
    /bin/mv "$APP_RESTORE_TEMP" "$APP_TARGET"
  fi
  validate_original_app "$APP_TARGET" || { print -u2 "恢复后的旧应用校验失败。"; false; }
elif [[ -d "$APP_TARGET" ]]; then
  CURRENT_VERSION=$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$APP_TARGET/Contents/Info.plist" 2>/dev/null || true)
  [[ "$CURRENT_VERSION" == "2.0.0" ]] && validate_v2_unregister_app "$APP_TARGET" || { print -u2 "应用在回滚期间发生意外变化。"; false; }
  /bin/mv "$APP_TARGET" "$BACKUP/rolled-back-v2-$STAMP.app"
fi

restore_file "$BACKUP/.had-cli" "$ROLLBACK_STAGE/qiuqiu-companionctl" "$CLI_TARGET" "$BACKUP/rolled-back-v2-qiuqiu-companionctl-$STAMP"
restore_file "$BACKUP/.had-status" "$ROLLBACK_STAGE/status.json" "$STATUS" "$BACKUP/rolled-back-v2-status-$STAMP.json"
restore_file "$BACKUP/.had-state-v1" "$ROLLBACK_STAGE/state.json" "$STATE_V1" "$BACKUP/rolled-back-v2-state-v1-$STAMP.json"
restore_file "$BACKUP/.had-state-v2" "$ROLLBACK_STAGE/state-v2.json" "$STATE_V2" "$BACKUP/rolled-back-v2-state-v2-$STAMP.json"
restore_directory "$BACKUP/.had-commands" "$ROLLBACK_STAGE/Commands" "$COMMANDS" "$BACKUP/rolled-back-v2-Commands-$STAMP"
restore_file "$BACKUP/.had-migrate-marker" "$ROLLBACK_STAGE/migrate-login-item" "$MIGRATE_MARKER" "$BACKUP/rolled-back-v2-migrate-login-item-$STAMP"
restore_file "$BACKUP/.had-agent" "$ROLLBACK_STAGE/com.oldking.qiuqiu-companion.plist" "$AGENT" "$BACKUP/rolled-back-v2-companion-agent-$STAMP.plist"
restore_file "$BACKUP/.had-health-agent" "$ROLLBACK_STAGE/com.oldking.qiuqiu-health.plist" "$OLD_HEALTH_AGENT" "$BACKUP/rolled-back-v2-health-agent-$STAMP.plist"

if [[ -f "$BACKUP/.agent-was-loaded" ]]; then
  if ! /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-companion" >/dev/null 2>&1; then
    /bin/launchctl bootstrap "gui/$UID_VALUE" "$AGENT"
  fi
  /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-companion" >/dev/null
elif [[ -f "$BACKUP/.had-agent" ]]; then
  if /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-companion" >/dev/null 2>&1; then
    print -u2 "旧 companion 服务原先未加载，但当前仍处于加载状态。"
    false
  fi
fi
if [[ -f "$BACKUP/.health-agent-was-loaded" ]]; then
  if ! /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-health" >/dev/null 2>&1; then
    /bin/launchctl bootstrap "gui/$UID_VALUE" "$OLD_HEALTH_AGENT"
  fi
  /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-health" >/dev/null
elif [[ -f "$BACKUP/.had-health-agent" ]]; then
  if /bin/launchctl print "gui/$UID_VALUE/com.oldking.qiuqiu-health" >/dev/null 2>&1; then
    print -u2 "旧 health 服务原先未加载，但当前仍处于加载状态。"
    false
  fi
fi

if [[ -f "$BACKUP/.app-was-running" && -d "$APP_TARGET" ]]; then
  if [[ -f "$BACKUP/.agent-was-loaded" ]]; then
    wait_for_companion_start
  else
    /usr/bin/open "$APP_TARGET"
    wait_for_companion_start
  fi
fi

/usr/bin/find "$ROLLBACK_STAGE" -depth -delete 2>/dev/null || true
/bin/mv "$BACKUP/rollback-in-progress" "$BACKUP/rollback-in-progress.completed-$STAMP"
/usr/bin/touch "$BACKUP/rollback-complete"
ROLLBACK_MUTATING=0
trap - ERR INT TERM
print "球球已回滚。使用的备份：$BACKUP"
