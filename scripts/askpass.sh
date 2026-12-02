#!/bin/sh
# SSH_ASKPASS helper used by the sshpass() wrapper in common.sh.
printf '%s\n' "$SECURITYCAM_SSH_PASS"
