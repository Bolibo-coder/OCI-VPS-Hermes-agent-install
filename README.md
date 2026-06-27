# OCI-VPS-Hermes-agent-install
install script for OCI VPS Hermes agent

Used recipe.txt as guide, debugged/fixed with local Qwen 3.6 AI.
Setup locale in the install-hermes.sh script; eg:
      USER_ACCOUNT="ubuntu"
      HERMES_BASE_PATH="/home/ubuntu/hermes"
      LOG_FILE="$HERMES_BASE_PATH/$(basename "${0%.*}").log"
