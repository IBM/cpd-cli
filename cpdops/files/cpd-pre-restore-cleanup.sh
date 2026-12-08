#!/bin/bash

# Licensed Materials - Property of IBM
# (c) Copyright IBM Corporation 2025. All Rights Reserved.
# 
# Note to U.S. Government Users Restricted Rights:
# Use, duplication or disclosure restricted by GSA ADP Schedule
# Contract with IBM Corp.

VERSION=1.0.4

# CNCF (non-OpenShift) clusters have no oc CLI, so use kubectl when oc is not installed
if command -v oc > /dev/null 2>&1; then
  KUBE_CLI=oc
  IS_CNCF=false
else
  KUBE_CLI=kubectl
  IS_CNCF=true
fi

############################################################
# Color Escape Codes                                       #
############################################################
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

############################################################
# Help                                                     #
############################################################
Help()
{
   # Display Help
   echo "CPD pre-restore namespace cleanup script"
   echo
   echo "Syntax: ${0} [--tenant-operator-namespace/-t|--additional-namespaces/-a|--exclude-pvc-finalizer-removal|-h/--help]"
   echo "options:"
   echo "-t, --tenant-operator-namespace   CPD operator namespace"
   echo "-a, --additional-namespaces       List of additional namespaces to delete"
   echo "--exclude-pvc-finalizer-removal   Do not force remove finalizers from PersistentVolumeClaims;"
   echo "                                  PVCs are deleted with '${KUBE_CLI} delete' instead, so their finalizers"
   echo "                                  stay until Kubernetes finishes deleting the PVC"
   echo "-h, --help                        Help for ${0}"
   echo
}

############################################################
# Cleanup                                                  #
############################################################
Cleanup()
{
  local namespaces_to_delete="${1}"
  local tenant_operator_namespace="${2}"

  # region - helper functions
  # Used instead of clear_finalizers for PVCs when --exclude-pvc-finalizer-removal
  # is set: PVCs are deleted normally so their finalizers stay until Kubernetes
  # has finished cleaning up.
  function delete_pvcs()
  {
    local namespace=$1
    local resource_type=$2

    echo -e
    echo -e "${BLUE}** --exclude-pvc-finalizer-removal set - deleting resource type \"${resource_type}\" in namespace \"${namespace}\" without removing finalizers...${NC}"
    get_resources=$(${KUBE_CLI} get -n "${namespace}" "${resource_type}" 2>&1)
    if [ $? -ne 0 ]; then
        echo -e "${YELLOW}resource type \"${resource_type}\" not found - skipping...${NC}"
        return
    fi
    none_found=$(echo -e $get_resources | grep "No resources found")
    if [ $? -eq 0 ]; then
        echo -e "${YELLOW}no resources for \"${resource_type}\" found - skipping...${NC}"
        return
    fi

    resources=$(${KUBE_CLI} get -n $namespace $resource_type -o jsonpath='{range .items[*]}{.metadata.name} {end}')
    while read -r i; do
        ${KUBE_CLI} delete -n "${namespace}" "${resource_type}" $i --wait=false --ignore-not-found
    done <<< "$resources"
  }

  function clear_finalizers()
  {
    local namespace=$1
    local resource_type=$2
    if [ -z "${resource_type}" ]; then
        echo -e "${RED}usage: clear_finalizers <namespace> <resource_type>${NC}"
        return
    fi

    if [ "${exclude_pvc_finalizer_removal}" = "true" ]; then
      case "${resource_type}" in
        persistentvolumeclaims|persistentvolumeclaims.*|pvc|pvc.*)
          return
          ;;
      esac
    fi

    echo -e
    echo -e "${BLUE}** clearing finalizers for resource type \"${resource_type}\" in namespace \"${namespace}\"...${NC}"
    get_resources=$(${KUBE_CLI} get -n "${namespace}" "${resource_type}" 2>&1)
    if [ $? -ne 0 ]; then
        echo -e "${YELLOW}resource type \"${resource_type}\" not found - skipping...${NC}"
        return
    fi
    none_found=$(echo -e $get_resources | grep "No resources found")
    if [ $? -eq 0 ]; then
        echo -e "${YELLOW}no resources for \"${resource_type}\" found - skipping...${NC}"
        return
    fi

    resources=$(${KUBE_CLI} get -n $namespace $resource_type -o jsonpath='{range .items[*]}{.metadata.name} {end}')
    while read -r i; do
        ${KUBE_CLI} patch -n "${namespace}" "${resource_type}" $i -p '{"metadata":{"finalizers":[]}}' --type=merge
    done <<< "$resources"
  }

  # Deletes any ValidatingWebhookConfiguration or MutatingWebhookConfiguration
  # whose clientConfig.service.namespace matches the given namespace.
  # This prevents "failed calling webhook: service not found" errors when the
  # operator backing a webhook has already been removed before the namespace
  # is deleted (e.g. DataStax, PostgreSQL, ibm-pg, or any future operator).
  function delete_stale_webhooks_for_namespace()
  {
    local namespace=$1

    echo -e
    echo -e "${BLUE}** Deleting stale ValidatingWebhookConfiguration(s) with service in namespace \"${namespace}\"...${NC}"
    local vwc_names
    vwc_names=$(${KUBE_CLI} get validatingwebhookconfigurations.admissionregistration.k8s.io \
      -o jsonpath="{range .items[*]}{.metadata.name}{'\t'}{range .webhooks[*]}{.clientConfig.service.namespace}{' '}{end}{'\n'}{end}" 2>/dev/null \
      | awk -v ns="${namespace}" '$0 ~ "(^|\t| )"ns"( |\t|$)" {print $1}')
    if [ -n "${vwc_names}" ]; then
      echo -e "${YELLOW}The following ValidatingWebhookConfiguration(s) were found with backend service in namespace \"${namespace}\":${NC}"
      echo -e "${vwc_names}"
      echo -e
      echo -e "${RED}>>> Delete these ValidatingWebhookConfiguration(s)? Leaving them will block namespace deletion.${NC} (y/n)"
      read -p "? " -n 1 -r; echo -e
      if [[ "${REPLY}" =~ ^[Yy]$ ]]; then
        echo "${vwc_names}" | xargs ${KUBE_CLI} delete validatingwebhookconfigurations.admissionregistration.k8s.io --ignore-not-found
      else
        echo -e "${RED}Skipped deletion of ValidatingWebhookConfiguration(s). You must manually remove namespace \"${namespace}\" after resolving the webhooks.${NC}"
        echo -e "${RED}To manually delete the namespace run: ${KUBE_CLI} delete namespace \"${namespace}\"${NC}"
        exit 1
      fi
    else
      echo -e "${YELLOW}No stale ValidatingWebhookConfiguration(s) found for namespace \"${namespace}\" - skipping...${NC}"
    fi

    echo -e
    echo -e "${BLUE}** Deleting stale MutatingWebhookConfiguration(s) with service in namespace \"${namespace}\"...${NC}"
    local mwc_names
    mwc_names=$(${KUBE_CLI} get mutatingwebhookconfigurations.admissionregistration.k8s.io \
      -o jsonpath="{range .items[*]}{.metadata.name}{'\t'}{range .webhooks[*]}{.clientConfig.service.namespace}{' '}{end}{'\n'}{end}" 2>/dev/null \
      | awk -v ns="${namespace}" '$0 ~ "(^|\t| )"ns"( |\t|$)" {print $1}')
    if [ -n "${mwc_names}" ]; then
      echo -e "${YELLOW}The following MutatingWebhookConfiguration(s) were found with backend service in namespace \"${namespace}\":${NC}"
      echo -e "${mwc_names}"
      echo -e
      echo -e "${RED}>>> Delete these MutatingWebhookConfiguration(s)? Leaving them will block namespace deletion.${NC} (y/n)"
      read -p "? " -n 1 -r; echo -e
      if [[ "${REPLY}" =~ ^[Yy]$ ]]; then
        echo "${mwc_names}" | xargs ${KUBE_CLI} delete mutatingwebhookconfigurations.admissionregistration.k8s.io --ignore-not-found
      else
        echo -e "${RED}Skipped deletion of MutatingWebhookConfiguration(s). You must manually remove namespace \"${namespace}\" after resolving the webhooks.${NC}"
        echo -e "${RED}To manually delete the namespace run: ${KUBE_CLI} delete namespace \"${namespace}\"${NC}"
        exit 1
      fi
    else
      echo -e "${YELLOW}No stale MutatingWebhookConfiguration(s) found for namespace \"${namespace}\" - skipping...${NC}"
    fi
  }

  local remainingFinalizerResourceTypes=""
  function get_remaining_ns_finalizer_resource_types()
  {
    local namespace=$1
    if [ -z "${namespace}" ]; then
        echo -e "${RED}usage: get_remaining_ns_finalizer_resource_types <namespace>${NC}"
        remainingFinalizerResourceTypes=""
        return
    fi 

    # grab remaining resource instances with finalizers from the ${KUBE_CLI} describe of the namespace
    describe=$(${KUBE_CLI} describe ns $namespace) 
    remaining=$(grep -oE '[^ ]+ has [0-9]+ resource instances' <<< "${describe}" | awk '{print $1}')
    if [ -z "${remaining}" ]; then
        remainingFinalizerResourceTypes=""
        return
    fi

    # return comma-separated resource types that have remaining finalizers
    remainingFinalizerResourceTypes=$(echo "${remaining}" | tr '\n' ',' | tr ' ' ',' | sed 's/,$//') 
    return 
  }

  function check_namespace_exists() 
  {
    local namespace=$1
    if [[ "${IS_CNCF}" == "true" ]]; then
      ${KUBE_CLI} version > /dev/null 2>&1
    else
      oc whoami > /dev/null 2>&1
    fi
    if [ $? -ne 0 ]; then
      echo -e
      echo -e "${RED}Error: failed to connect to the cluster${NC}"
      echo -e
      echo -e "  Verify you are logged in to your cluster via ${KUBE_CLI}"
      exit 1
    fi
    ${KUBE_CLI} get namespace "${namespace}" > /dev/null 2>&1
    if [ $? -ne 0 ]; then
      echo -e
      echo -e "${GREEN}**  SUCCESS - namespace \"${namespace}\" does not exist / already deleted.${NC}"
      exit 0
    fi
  }

  function delete_namespace()
  {
    local namespace=$1
    echo -e
    echo -e "${BLUE}** deleting subscriptions in namespace \"${namespace}\"...${NC}"
    ${KUBE_CLI} delete subscriptions -n ${namespace} --all

    echo -e
    echo -e "${BLUE}** deleting namespace \"${namespace}\"...${NC}"
    nohup ${KUBE_CLI} delete namespace "${namespace}" > /dev/null 2>&1&

    if [ "${exclude_pvc_finalizer_removal}" = "true" ]; then
      delete_pvcs "${namespace}" "persistentvolumeclaims"
    fi

    echo -e "${BLUE}** clearing finalizers for the following resource types:${NC}"
    echo -e "${resource_types}"
    for resource_type in ${resource_types//,/ }
    do
      clear_finalizers "${namespace}" "${resource_type}"
    done

    echo -e
    echo -e "${BLUE}** finished clearing finalizers for resource in namespace \"${namespace}\"...${NC}"
    echo -e

    retry_limit=35
    retry_delay=6
    for i in $(seq $retry_limit)
    do
      echo -e
      echo -e "${BLUE}** waiting for termination of namespace \"${namespace}\"...${NC}"
      echo -e "sleeping for ${retry_delay}s... (retry attempt ${i}/${retry_limit})"
      sleep $retry_delay
      
      ${KUBE_CLI} get ns "${namespace}" > /dev/null 2>&1
      if [ $? -ne 0 ]; then
        echo -e
        echo -e "${GREEN}**  SUCCESS - namespace \"${namespace}\" deleted.${NC}"
        return
      fi

      get_remaining_ns_finalizer_resource_types "${namespace}"
      if [ -z "${remainingFinalizerResourceTypes}" ]; then
        continue
      fi

      echo -e
      echo -e "${BLUE}** found remaining resource types with finalizers in namespace \"${namespace}\"${NC}"
      echo -e "${remainingFinalizerResourceTypes}"
      echo -e
      for resource_type in ${remainingFinalizerResourceTypes//,/ }
      do
        clear_finalizers "${namespace}" "${resource_type}"

        if [ "${resource_type}" = "pods." ]; then
          echo -e
          echo -e "${BLUE}** force deleting lingering pods in namespace \"${namespace}\"...${NC}"
          ${KUBE_CLI} delete pods -n ${namespace} --all --force
        fi
      done
    done

    get_remaining_ns_finalizer_resource_types "${namespace}"
    if [ ! -z "${remainingFinalizerResourceTypes}" ]; then
      echo "${remainingFinalizerResourceTypes}" | tr '\n' ','
    fi

    echo -e
    echo -e
    echo -e "${RED}**  FAILED - timed out waiting for termination of namespace \"${namespace}\"${NC}              "                                                 
    echo -e

  }
  # endregion - functions

  echo -e
  echo -e "${BLUE}** Initializing cleanup process...${NC}"

  echo -e
  echo -e "${BLUE}** Check cluster-info${NC}"
  ${KUBE_CLI} cluster-info
  if [ $? -ne 0 ]; then
    exit 1
  fi
  echo -e
  echo -e "${RED}>>> Is this the cluster where you want to delete the namespace(s)?${NC} (y/n)"
  read -p "? " -n 1 -r; echo -e
  if [[ ! "${REPLY}" =~ ^[Yy]$ ]]; then
    echo -e "Aborted cleanup operation.\n"
    exit 1
  fi

  echo
  for namespace in ${namespaces_to_delete}; do
    echo -e "${BLUE}** Validating namespace exists: \"${namespace}\"...${NC}"
    check_namespace_exists "${namespace}"
    echo -e "Validated namespace exists: \"${namespace}\"\n"
  done

  echo -e
  echo -e "${RED}>>> Are you sure you want to delete the above namespace(s)? This action is destructive and cannot be undone, even if canceled.${NC} (y/n)"
  read -p "? " -n 1 -r; echo -e
  if [[ ! "${REPLY}" =~ ^[Yy]$ ]]; then
    echo -e "Aborted cleanup operation.\n"
    exit 1
  fi

  remaining_namespaces=""
  for namespace in ${namespaces_to_delete}; do
    # ---------------------------------------------------------------
    # Delete webhook configurations BEFORE deleting the namespace.
    # Webhooks whose backend service is gone cause "failed calling
    # webhook: service not found" InternalErrors that block patch
    # from clearing finalizers, permanently stalling namespace deletion.
    # ---------------------------------------------------------------

    echo -e
    echo -e "${BLUE}** Deleting ValidatingWebhookConfiguration(s) associated with namespace: \"${namespace}\"...${NC}"
    ${KUBE_CLI} delete validatingwebhookconfigurations.admissionregistration.k8s.io -l olm.owner.namespace=${namespace} 2>/dev/null || true
    ${KUBE_CLI} delete validatingwebhookconfigurations.admissionregistration.k8s.io "postgresql-operator-validating-webhook-configuration-${namespace}" 2>/dev/null || true
    ${KUBE_CLI} delete validatingwebhookconfigurations.admissionregistration.k8s.io "postgresql-operator-validating-webhook-configuration" 2>/dev/null || true
    ${KUBE_CLI} delete validatingwebhookconfigurations.admissionregistration.k8s.io "datastax-mc-cass-operator-${namespace}" 2>/dev/null || true

    echo -e
    echo -e "${BLUE}** Deleting MutatingWebhookConfiguration(s) associated with namespace: \"${namespace}\"...${NC}"
    ${KUBE_CLI} delete mutatingwebhookconfigurations.admissionregistration.k8s.io "postgresql-operator-mutating-webhook-configuration" 2>/dev/null || true
    ${KUBE_CLI} delete mutatingwebhookconfigurations.admissionregistration.k8s.io "postgresql-operator-mutating-webhook-configuration-${namespace}" 2>/dev/null || true
    ${KUBE_CLI} delete mutatingwebhookconfigurations.admissionregistration.k8s.io "postgresql-operator-webhook-service.${namespace}" 2>/dev/null || true
    ${KUBE_CLI} delete mutatingwebhookconfigurations.admissionregistration.k8s.io "datastax-mc-cass-operator-${namespace}" 2>/dev/null || true

    # Generic: find and delete any remaining ValidatingWebhookConfiguration or
    # MutatingWebhookConfiguration whose clientConfig.service.namespace
    # matches this namespace (covers DataStax, ibm-pg, and any future operator
    # not covered by the hardcoded names above).
    delete_stale_webhooks_for_namespace "${namespace}"

    echo -e
    echo -e "${BLUE}** Deleting namespace: \"${namespace}\"...${NC}"
    delete_namespace "${namespace}"

    ${KUBE_CLI} get ns "${namespace}" > /dev/null 2>&1
    if [ $? -eq 0 ]; then
      echo -e "${RED}** Namespace not deleted: \"${namespace}\"${NC}"
      remaining_namespaces+="${namespace},"
    fi


    echo -e
    echo -e "${BLUE}** Deleting Released PersistentVolume(s) associated with namespace: \"${namespace}\"...${NC}"
    ${KUBE_CLI} get pv --no-headers | grep "Released.*${namespace}/.*" | awk '{print $1}' | xargs ${KUBE_CLI} delete pv

    # SecurityContextConstraints are OpenShift-only
    if [[ "${IS_CNCF}" != "true" ]]; then
      echo -e
      echo -e "${BLUE}** Deleting SecurityContextConstraint(s) associated with namespace: \"${namespace}\"...${NC}"
      ${KUBE_CLI} get scc | grep ${namespace} | awk '{print $1}' | xargs ${KUBE_CLI} delete scc
    fi
    
  done

  if [[ -n "${remaining_namespaces}" ]]; then
    remaining_namespaces="${remaining_namespaces%,}"

    echo -e
    echo -e
    echo -e "${RED}**  FAILED - timed out waiting for termination of namespace(s): \"${remaining_namespaces}\"${NC}                                                                "                                                 
    echo -e "                                                                                                                                                                      " 
    echo -e "    This indicates there may be some finalizers remaining on resources or pods stuck in a Terminating state that need to be manually force-deleted in each namespace. "                                                                                           
    echo -e "                                                                                                                                                                      " 
    echo -e "    If you need to re-run this clean up script, you can use \`${0} --additional-namespaces=${remaining_namespaces}\`                                                  "                                                                                           
    echo -e

    exit 1
  fi

  
  echo -e
  echo -e "** Finished CPD namespace cleanup"
}


############################################################
############################################################
# Main program                                             #
############################################################
############################################################

############################################################
# Process input options                                    #
############################################################
while [ $# -gt 0 ]; do
  case "$1" in
    -t=*|--tenant-operator-namespace=*)
      tenant_operator_namespace="${1#*=}"
      ;;
    -a=*|--additional-namespaces=*)
      additional_namespaces="${1#*=}"
      ;;
    --exclude-pvc-finalizer-removal)
      exclude_pvc_finalizer_removal="true"
      ;;
    -h| --help)
      Help
      exit 0
      ;;
    *)
      printf "Error: unknown option: $1\n"
      exit 1
  esac
  shift
done

if [ -z "${tenant_operator_namespace}" ] && [ -z "${additional_namespaces}" ]; then
   echo "Either --tenant-operator-namespace or --additional-namespaces must be specified."
   exit 1
fi

echo
echo -e "tenant_operator_namespace: ${tenant_operator_namespace:-<empty>}"
echo -e "additional_namespaces: ${additional_namespaces:-<empty>}"
echo -e "exclude_pvc_finalizer_removal: ${exclude_pvc_finalizer_removal:-false}"
echo

resolved_namespaces=""

if [ -n "${tenant_operator_namespace}" ]; then
  echo -e "${BLUE}** Resolving namespace members from NamespaceScope of tenant operator namespace=\"${tenant_operator_namespace}\"...${NC}"
  namespace_members=$(${KUBE_CLI} get nss -n "${tenant_operator_namespace}" common-service -o jsonpath='{.spec.namespaceMembers}' 2>&1)
  if [ $? -ne 0 ]; then
    echo -e "${RED}Failed to resolve namespace members from tenant operator namespace=\"${tenant_operator_namespace}\", err=${namespace_members}${NC}"
    echo 
    echo -e "${RED}If the tenant operator namespace or the common-service NamespaceScope CR is not present, you may alternatively specify the list of namespaces to delete using --additional-namespaces=<example-ns-a,example-ns-b,...> ${NC}"
    exit 1
  fi
  echo -e "namespace_members: ${namespace_members}, tenant_operator_namespace=\"${tenant_operator_namespace}\"\n"
  resolved_namespaces=$(echo "${namespace_members}" | jq -c '.[]' | tr -d '"')
fi

additional_namespaces=$(echo "${additional_namespaces}" | tr , "\n")
resolved_namespaces=$(echo -e "${resolved_namespaces}\n${additional_namespaces}" | xargs)
echo -e "resolved_namespaces: ${resolved_namespaces}\n"

Cleanup "${resolved_namespaces}"
