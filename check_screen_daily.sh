#!/bin/bash

# IF IT WORKED, DO NOT EDIT THIS UNLESS YOU KNOW WHAT YOU ARE DOING. CAUSE I'M SURE AS HELL DON'T KNOW WHAT I DID!!!

#Block Ctrl+C
trap 'echo "       Ctrl+C is disabled"' SIGINT

# Map vnc list
mapfile -t devices < devices.txt

# Initialize status flags
statuses=()
for d in "${devices[@]}"; do statuses+=("[    ] $d"); done

# Print current task list
print_status() {
  clear
  echo "Device Check Status"
  echo "----------------------"
  for i in "${!statuses[@]}"; do
    printf "%2d) %s\n" $((i+1)) "${statuses[$i]}"
  done
  echo ""
}

result="Result:"

# Ansible Vault helper
ANSIBLE_PROJECT="/home/noc/ansible"        
INVENTORY="$ANSIBLE_PROJECT/inventory"

vault_pass_for_device() {
  local device="$1"
  local fqdn="${device}.vpn.ipsip.eu"
  local json pass

  # ask Ansible
  json="$(
    PYTHONNOUSERSITE=1 ANSIBLE_CONFIG="$ANSIBLE_PROJECT/ansible.cfg" \
    ansible-inventory -i "$INVENTORY" --host "$fqdn" 2>/dev/null
  )" || return 1

  # return v2 secret
  pass="$(printf "%s" "$json" | jq -r '.device_password // empty')"
  [[ -n "$pass" ]] || return 1
  printf '%s' "$pass"
}

# Check port free
wait_for_port() {
  # $1 = host (default: 127.0.0.1), $2 = port, $3 = timeout seconds
  local host="${1:-127.0.0.1}" port="${2:?port required}" timeout="${3:-10}"
  local start ts
  start=$(date +%s)
  while :; do
    # portable tcp check via bash tcp sockets
    if exec 3<>"/dev/tcp/${host}/${port}" 2>/dev/null; then
      exec 3>&- 3<&-
      return 0
    fi
    ts=$(date +%s)
    if (( ts - start >= timeout )); then
      return 1
    fi
    sleep 0.2
  done
}

# open ssh tunnel, group their PID so we can kill them all at once
open_ssh_tunnel() {
  local host="${1:?host required}"
  local password="${2:?password required}"

  # To whoever is gonna read this shit: Don’t disable Pubkey here, our ProxyJump needs keys to reach the bastion.
  # Let sshpass answer only when a password is requested on the *inner* hop.
  SSHPASS="$password" setsid sshpass -e ssh \
    -o NumberOfPasswordPrompts=1 \
    -o StrictHostKeyChecking=no \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 \
    -N "$host" >/tmp/ssh_${host}.log 2>&1 &

  echo $!   # return the parent PID; we’ll derive the PGID from it
}

#Clean up the shit
kill_ssh_group() {
  local pid="${1:?pid required}"
  # Get process group id of the ssh we started
  local pgid
  pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')"
  # Kill the entire group (leading minus means “process group”)
  [[ -n "$pgid" ]] && kill -TERM "-${pgid}" 2>/dev/null
}

# Main loop
while true; do
  print_status
  echo "$result"
  echo "Select device number to check (or 'q' to quit):"
  read -rp "> " choice

  if [[ "$choice" =~ ^[Qq]$ ]]; then
    echo "Exiting."
    break
  fi

  index=$((choice - 1))

  if [[ "$index" -lt 0 || "$index" -ge "${#devices[@]}" ]]; then
    echo "Invalid selection. Try again."
    sleep 1
    continue
  fi

  device="${devices[$index]}"

  echo "Connecting to $device..."
  pass="$(vault_pass_for_device "$device")" || { echo "No vault password for $device"; continue; }

  # FIXED: function call syntax and argument passing; capture PID
  ssh_pid="$(open_ssh_tunnel "${device}.vpn.ipsip.eu" "$pass")"

  # FIXED: proper call (no commas/parentheses); add timeout
  if ! wait_for_port 127.0.0.1 5900 10; then
    echo "Tunnel didn't become ready; cleaning up…"
    kill_ssh_group "$ssh_pid"
    wait "$ssh_pid" 2>/dev/null
    continue
  fi

  echo "Launching TigerVNC for $device..."
  vncviewer "localhost:5900" &
  vnc_pid=$!

  echo ""
  echo "Actions:"
  echo "  1) Mark DONE and exit"
  echo "  2) Mark RECHECK and exit"

  while true; do
    read -rp "Choose [1-2]: " action
    case "$action" in
      1)
        echo "Marking $device as DONE and exiting..."
        # Clean up processes
        kill "$vnc_pid" 2>/dev/null
        kill_ssh_group "$ssh_pid"
        wait "$vnc_pid" "$ssh_pid" 2>/dev/null

        result="Result: $device is ok"
        statuses[$index]="[  DONE   ] $device"
        break
        ;;
      2)
        echo "Marking $device as RECHECK and exiting..."
        # Clean up processes
        kill "$vnc_pid" 2>/dev/null
        kill_ssh_group "$ssh_pid"
        wait "$vnc_pid" "$ssh_pid" 2>/dev/null

        result="Result: $device marked for recheck"
        statuses[$index]="[ RECHECK ] $device"
        break
        ;;
      *)
        echo "Invalid choice. Please enter 1 or 2."
        ;;
    esac
  done

  # All this shit does is kill, but only what we started; pass the ssh PID to group killer
  kill "$vnc_pid" 2>/dev/null
  kill_ssh_group "$ssh_pid"
  wait "$vnc_pid" "$ssh_pid" 2>/dev/null

  #result="Result: $device is ok"
  #statuses[$index]="[Done] $device"
done

echo "All devices checked or user exited."
