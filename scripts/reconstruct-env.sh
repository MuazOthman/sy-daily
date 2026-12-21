#!/bin/bash

# Rebuilds an env file from the deployed production stack, for manual review.
#
#   ./scripts/reconstruct-env.sh           write reconstructed.production.env
#   ./scripts/reconstruct-env.sh --force   replace an earlier reconstruction
#
# - Read-only on AWS, and never reads or changes .env.
# - The output holds real secrets in plain text. It is gitignored (*.env) and
#   readable only by you. Delete it once you have copied what you need.
# - Only variable names are printed, never values.
#
# Requires the AWS CLI and jq. Uses your default AWS profile, or AWS_PROFILE.

set -e
set -o pipefail
umask 077

cd "$(dirname "$0")/.."

OUTPUT_FILE="reconstructed.production.env"

case "${1:-}" in
  "") FORCE=false ;;
  --force) FORCE=true ;;
  *) echo "Usage: $0 [--force]" >&2; exit 2 ;;
esac

for tool in aws jq git; do
  command -v "$tool" >/dev/null || { echo "Error: $tool is required" >&2; exit 1; }
done

if ! git check-ignore -q "$OUTPUT_FILE"; then
  echo "Error: $OUTPUT_FILE is not gitignored, refusing to write secrets to it" >&2
  exit 1
fi

if [ -L "$OUTPUT_FILE" ]; then
  echo "Error: $OUTPUT_FILE is a symlink, refusing to write through it" >&2
  exit 1
fi

if [ -e "$OUTPUT_FILE" ] && [ "$FORCE" != true ]; then
  echo "Error: $OUTPUT_FILE already exists. Use --force to replace it" >&2
  exit 1
fi

STACK_NAME=$(grep 'stack_name = ' samconfig.toml | cut -d '"' -f 2)
REGION=$(grep 'region = ' samconfig.toml | cut -d '"' -f 2)

# Prints a function's environment variables as JSON
function_env() {
  local name
  name=$(aws cloudformation describe-stack-resource --region "$REGION" \
    --stack-name "$STACK_NAME" --logical-resource-id "$1" \
    --query StackResourceDetail.PhysicalResourceId --output text)
  aws lambda get-function-configuration --region "$REGION" \
    --function-name "$name" --query Environment.Variables --output json
}

echo "Reading configuration of stack $STACK_NAME ($REGION)..."

SUMMARIZE_ENV=$(function_env SummarizeFunction)
PUBLISH_ENV=$(function_env PublishToWebsiteFunction)
ENGLISH_ENV=$(function_env PostToTelegramEnglishFunction)
ARABIC_ENV=$(function_env PostToTelegramArabicFunction)
# Secret parameters come back masked, but AlertEmail is not a secret parameter
STACK_PARAMS=$(aws cloudformation describe-stacks --region "$REGION" \
  --stack-name "$STACK_NAME" --query 'Stacks[0].Parameters' --output json)

CONTENT=""
MISSING=""

add_line() {
  CONTENT="${CONTENT}$1"$'\n'
}

# add_value NAME VALUE [optional]
add_value() {
  local name="$1" value="$2"
  case "$value" in
    *\'* | *$'\n'*)
      # Can't be written safely for both `source .env` and dotenv
      add_line "# $name contains a quote or line break: copy it by hand"
      value=""
      ;;
  esac
  if [ -z "$value" ]; then
    add_line "$name="
    if [ "${3:-}" = optional ]; then
      echo "  empty    $name (optional)"
    else
      echo "  MISSING  $name"
      MISSING="$MISSING $name"
    fi
  else
    add_line "$name='$value'"
    echo "  found    $name"
  fi
}

# from_env JSON KEY
from_env() {
  printf '%s' "$1" | jq -r --arg key "$2" '.[$key] // ""'
}

ALERT_EMAIL_VALUE=$(printf '%s' "$STACK_PARAMS" |
  jq -r '[.[] | select(.ParameterKey == "AlertEmail") | .ParameterValue][0] // ""')

add_line "# Reconstructed from the deployed stack $STACK_NAME on $(date -u '+%Y-%m-%d %H:%M UTC')"
add_line "# Contains real secrets. Review it, copy what you need to .env, then delete it."
add_line ""
add_line "# Not recoverable: no Lambda function uses the bot token, and CloudFormation masks it."
add_line "# Take it from an older .env, or from @BotFather."
add_value TELEGRAM_BOT_TOKEN ""
add_value TELEGRAM_API_ID "$(from_env "$ENGLISH_ENV" TELEGRAM_API_ID)"
add_value TELEGRAM_API_HASH "$(from_env "$ENGLISH_ENV" TELEGRAM_API_HASH)"
add_value SESSION_STRING "$(from_env "$ENGLISH_ENV" SESSION_STRING)"
add_line ""
add_value TELEGRAM_CHANNEL_ID_ENGLISH "$(from_env "$ENGLISH_ENV" TELEGRAM_CHANNEL_ID)"
add_value TELEGRAM_CHANNEL_ID_ARABIC "$(from_env "$ARABIC_ENV" TELEGRAM_CHANNEL_ID)"
add_line ""
add_value OPENAI_API_KEY "$(from_env "$SUMMARIZE_ENV" OPENAI_API_KEY)"
add_value ANTHROPIC_API_KEY "$(from_env "$SUMMARIZE_ENV" ANTHROPIC_API_KEY)" optional
add_line "# The model deployed now. Change it here if the next release should use another one."
add_value AI_MODEL "$(from_env "$SUMMARIZE_ENV" AI_MODEL)"
add_line ""
add_value GITHUB_TOKEN "$(from_env "$PUBLISH_ENV" GITHUB_TOKEN)"
add_value SIMULATE_WEBSITE_PUBLISH "$(from_env "$PUBLISH_ENV" SIMULATE_WEBSITE_PUBLISH)"
add_value ALERT_EMAIL "$ALERT_EMAIL_VALUE"

# Remove an earlier file first so the new one always gets owner-only permissions
rm -f "$OUTPUT_FILE"
printf '%s' "$CONTENT" > "$OUTPUT_FILE"

echo ""
echo "Wrote $OUTPUT_FILE (.env was not touched)"
if [ -n "$MISSING" ]; then
  echo "Fill in by hand:$MISSING"
fi
