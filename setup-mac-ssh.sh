#!/bin/bash
set -euo pipefail

# Run on the Mac that hosts claude-safe, under the intended SSH user.
mac_user="$(id -un)"
mac_user_home="$(dscl . -read "/Users/$mac_user" NFSHomeDirectory | sed 's/^NFSHomeDirectory: //')"

docker exec -u node claude-safe ssh -V

if ! nc -z -w 2 127.0.0.1 22; then
  echo 'Enabling Remote Login on this Mac (administrator password may be required).'
  sudo systemsetup -setremotelogin on
fi

docker exec -u node claude-safe sh -c '
  mkdir -p /home/node/.ssh
  chmod 700 /home/node/.ssh
  if [ ! -f /home/node/.ssh/mac_host ]; then
    ssh-keygen -t ed25519 -f /home/node/.ssh/mac_host -N "" -C claude-container
  fi
'

mac_public_key="$(docker exec -u node claude-safe cat /home/node/.ssh/mac_host.pub)"
mkdir -p "$mac_user_home/.ssh"
chmod 700 "$mac_user_home/.ssh"
touch "$mac_user_home/.ssh/authorized_keys"
chmod 600 "$mac_user_home/.ssh/authorized_keys"
if ! /usr/bin/grep -Fqx -- "$mac_public_key" "$mac_user_home/.ssh/authorized_keys"; then
  printf '\n%s\n' "$mac_public_key" >> "$mac_user_home/.ssh/authorized_keys"
fi

echo 'Expected Mac server fingerprint; compare it with the SSH prompt before accepting:'
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub

docker exec -it -u node claude-safe \
  ssh -o StrictHostKeyChecking=ask -o IdentitiesOnly=yes \
  -i /home/node/.ssh/mac_host \
  "$mac_user@host.docker.internal" 'whoami; sw_vers'
