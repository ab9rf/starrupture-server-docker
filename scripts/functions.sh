#!/bin/bash

#================
# Log Definitions
#================
export LINE='\n'                        # Line Break
export RESET='\033[0m'                  # Text Reset
export WhiteText='\033[0;37m'           # White

# Bold
export RedBoldText='\033[1;31m'         # Red
export GreenBoldText='\033[1;32m'       # Green
export YellowBoldText='\033[1;33m'      # Yellow
export CyanBoldText='\033[1;36m'        # Cyan
#================
# End Log Definitions
#================

LogInfo() {
  Log "$1" "$WhiteText"
}
LogWarn() {
  Log "$1" "$YellowBoldText"
}
LogError() {
  Log "$1" "$RedBoldText"
}
LogSuccess() {
  Log "$1" "$GreenBoldText"
}
LogAction() {
  Log "$1" "$CyanBoldText" "====" "===="
}
Log() {
  local message="$1"
  local color="$2"
  local prefix="$3"
  local suffix="$4"
  printf "$color%s$RESET$LINE" "$prefix$message$suffix"
}

# Returns 0 only if the last steamcmd run genuinely completed an install/update:
# steamcmd reported success, the manifest is not in a failed state, and the
# server executable exists on disk
verify_install() {
  local server_exec="$1"
  local manifest="$2"
  local steamcmd_log="$3"
  [ -f "${server_exec}" ] &&
    [ -f "${manifest}" ] &&
    grep -q "Success! App '3809400'" "${steamcmd_log}" &&
    grep -qE '"StateFlags"[[:space:]]+"4"' "${manifest}" &&
    ! grep -qE '"UpdateResult"[[:space:]]+"[1-9]' "${manifest}"
}

install() {
  LogAction "Starting server install"
  LogInfo "Installing StarRupture Dedicated Server (App ID: 3809400)"

  local login_cmd="login anonymous"
  if [ -n "${STEAM_USER}" ]; then
    LogInfo "Logging into Steam as ${STEAM_USER}"
    login_cmd="login ${STEAM_USER} ${STEAM_PASS:-} ${STEAM_GUARD:-}"
  fi

  local app_update_cmd="app_update 3809400"
  if [ -n "${SERVER_BRANCH}" ]; then
    LogInfo "Using server branch: ${SERVER_BRANCH}"
    app_update_cmd="${app_update_cmd} -beta ${SERVER_BRANCH}"
    if [ -n "${SERVER_BRANCH_PASSWORD}" ]; then
      app_update_cmd="${app_update_cmd} -betapassword ${SERVER_BRANCH_PASSWORD}"
    fi
  else
    LogInfo "Using public branch"
  fi
  app_update_cmd="${app_update_cmd} validate"

  local install_script="/tmp/install.scmd"
  cat > "${install_script}" <<EOF
@ShutdownOnFailedCommand 1
@NoPromptForPassword 1
@sSteamCmdForcePlatformType windows
force_install_dir /home/steam/server-files
${login_cmd}
${app_update_cmd}
quit
EOF

  local install_dir="/home/steam/server-files"
  local manifest="${install_dir}/steamapps/appmanifest_3809400.acf"
  local server_exec="${install_dir}/StarRupture/Binaries/Win64/StarRuptureServerEOS-Win64-Shipping.exe"
  local steamcmd_log="/tmp/steamcmd.log"

  # SteamCMD bug: a failed update can leave the appmanifest claiming the app
  # is installed, causing all later runs to no-op (state 0x6). Delete the
  # manifest when it records a failed state or the files are missing.
  # https://github.com/ValveSoftware/halflife/issues/1541
  if [ -f "${manifest}" ] && { [ ! -f "${server_exec}" ] || grep -qE '"StateFlags"[[:space:]]+"6"|"UpdateResult"[[:space:]]+"[1-9]' "${manifest}"; }; then
    LogWarn "Stale SteamCMD appmanifest detected - removing to force a clean update"
    rm -f "${manifest}"
  fi

  /home/steam/steamcmd/steamcmd.sh +runscript "${install_script}" 2>&1 | tee "${steamcmd_log}"

  if ! verify_install "${server_exec}" "${manifest}" "${steamcmd_log}"; then
    LogWarn "SteamCMD update did not complete cleanly - wiping install directory (keeping saved games) and retrying"
    local saved_dir="${install_dir}/StarRupture/Saved"
    local saved_backup="/home/steam/starrupture-saved-backup"
    rm -rf "${saved_backup}"
    [ -d "${saved_dir}" ] && mv "${saved_dir}" "${saved_backup}"
    find "${install_dir}" -mindepth 1 -delete
    if [ -d "${saved_backup}" ]; then
      mkdir -p "$(dirname "${saved_dir}")"
      mv "${saved_backup}" "${saved_dir}"
    fi
    /home/steam/steamcmd/steamcmd.sh +runscript "${install_script}" 2>&1 | tee "${steamcmd_log}"
  fi

  if ! verify_install "${server_exec}" "${manifest}" "${steamcmd_log}"; then
    LogError "Failed to install server files after recovery attempts"
    exit 1
  fi
}

# Attempt to shutdown the server gracefully
# Returns 0 if it is shutdown
# Returns 1 if it is not able to be shutdown
shutdown_server() {
    local return_val=0
    LogAction "Attempting graceful server shutdown"
    
    # Find the process ID
    local pid=$(pidof wine-preloader)
    
    if [ -n "$pid" ]; then
        # Send SIGTERM to allow graceful shutdown
        kill -SIGTERM "$pid"
        
        # Wait up to 30 seconds for process to exit
        local count=0
        while [ $count -lt 30 ] && kill -0 "$pid" 2>/dev/null; do
            sleep 1
            count=$((count + 1))
        done
        
        # Check if process is still running
        if kill -0 "$pid" 2>/dev/null; then
            LogWarn "Server did not shutdown gracefully, forcing shutdown"
            return_val=1
        else
            LogSuccess "Server shutdown gracefully"
        fi
    else
        LogWarn "Server process not found"
        return_val=1
    fi
    
    return "$return_val"
}

# Generate password JSON files
generate_password_files() {
    local server_files="$1"
    local admin_pass="$2"
    local player_pass="$3"
    
    # Clean up password files if passwords are empty
    if [ -z "$admin_pass" ] && [ -f "$server_files/Password.json" ]; then
        rm -f "$server_files/Password.json" && LogInfo "Removed admin password"
    fi
    if [ -z "$player_pass" ] && [ -f "$server_files/PlayerPassword.json" ]; then
        rm -f "$server_files/PlayerPassword.json" && LogInfo "Removed player password"
    fi
    
    [ -z "$admin_pass" ] && [ -z "$player_pass" ] && return
    
    LogInfo "Generating encrypted password files..."
    
    local response=$(curl -sf -X POST https://starrupture-utilities.com/passwords/ \
        -d "adminpassword=${admin_pass}" \
        -d "playerpassword=${player_pass}")
    
    if [ $? -ne 0 ]; then
        LogWarn "Failed to generate passwords via API. Generate manually at: https://starrupture-utilities.com/passwords/"
        return
    fi
    
    if [ -n "$admin_pass" ]; then
        local admin_encrypted=$(echo "$response" | jq -r '.adminpassword')
        echo "{\"password\":\"$admin_encrypted\"}" > "$server_files/Password.json" && LogSuccess "Admin password configured"
    fi
    
    if [ -n "$player_pass" ]; then
        local player_encrypted=$(echo "$response" | jq -r '.playerpassword')
        echo "{\"password\":\"$player_encrypted\"}" > "$server_files/PlayerPassword.json" && LogSuccess "Player password configured"
    fi
}
