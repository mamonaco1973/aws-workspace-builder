#!/bin/bash
# ==============================================================================
# validate.sh — print what the build produced and what you need to log in
#
# The registration code is what the WorkSpaces client asks for first. The
# custom bundle is the output of the lab: launch new WorkSpaces from it to get
# AD tools, Chrome and Notepad++ preinstalled.
# ==============================================================================

set -euo pipefail

export AWS_DEFAULT_REGION="us-east-1"
DIRECTORY_NAME="wbuilder.workspaces.com"
WEB_CLIENT_URL="https://us-east-1.webclient.amazonworkspaces.com/login"

note() { printf "NOTE: %-28s %s\n" "$1" "$2"; }
warn() { printf "WARN: %-28s %s\n" "$1" "$2"; }

regcode=$(aws workspaces describe-workspace-directories \
  --query "Directories[?DirectoryName=='${DIRECTORY_NAME}'].RegistrationCode" \
  --output text)

admin=$(aws secretsmanager get-secret-value --secret-id admin_ad_credentials \
  --query SecretString --output text)
admin_user=$(echo "${admin}" | jq -r .username)
admin_password=$(echo "${admin}" | jq -r .password)

# Builder WorkSpace (found by its Name tag)
ws_id=""
for id in $(aws workspaces describe-workspaces \
              --query "Workspaces[].WorkspaceId" --output text); do
  if aws workspaces describe-tags --resource-id "${id}" \
       --query "TagList[?Key=='Name'].Value" --output text \
       | grep -q "WBuilder WorkSpace"; then
    ws_id="${id}"
    break
  fi
done

# Newest image and bundle created by build_bundle.sh
image=$(aws workspaces describe-workspace-images \
  --query "sort_by(Images[?starts_with(Name,'wbuilder-image-')],&Created)[-1].[ImageId,Name,State]" \
  --output text)
bundle=$(aws workspaces describe-workspace-bundles \
  --query "Bundles[?starts_with(Name,'wbuilder-bundle-')] | [-1].[BundleId,Name]" \
  --output text)

echo ""
echo "============================================================================"
echo "WorkSpace Builder - Validation Output"
echo "============================================================================"
echo ""

if [ -n "${regcode}" ] && [ "${regcode}" != "None" ]; then
  note "WorkSpaces Registration Code:" "${regcode}"
else
  warn "WorkSpaces Registration Code:" "directory not registered"
fi
note "WorkSpaces URL:" "${WEB_CLIENT_URL}"
echo ""
note "Admin user (WorkSpace):" "${admin_user}"
note "Admin password:" "${admin_password}"
echo ""

if [ -n "${ws_id}" ]; then
  ws_state=$(aws workspaces describe-workspaces --workspace-ids "${ws_id}" \
    --query "Workspaces[0].State" --output text)
  note "Builder WorkSpace:" "${ws_id} (${ws_state})"
else
  warn "Builder WorkSpace:" "not found"
fi

if [ -n "${image}" ] && [ "${image}" != "None" ]; then
  read -r image_id image_name image_state <<< "${image}"
  note "Custom image:" "${image_id} ${image_name} (${image_state})"
else
  warn "Custom image:" "not found"
fi

if [ -n "${bundle}" ] && [ "${bundle}" != "None" ]; then
  read -r bundle_id bundle_name <<< "${bundle}"
  note "Custom bundle:" "${bundle_id} ${bundle_name}"
else
  warn "Custom bundle:" "not found"
fi

echo ""
