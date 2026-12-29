#!/usr/bin/env bash

require_ca_vars() {
  local var
  for var in WORKDIR CA_FQDN CA_PORT CA_DATA_DIR CA_NAME CA_PROVISIONER_NAME SERVICE_CERT_DURATION CA_ENABLE_ACME CA_IMAGE; do
    [[ -n "${!var:-}" ]] || fail "Missing required variable: $var"
  done

  validate_var_path "${WORKDIR}"
  validate_var_fqdn "${CA_FQDN}"
  validate_var_port "${CA_PORT}"
  validate_var_path "${CA_DATA_DIR}"
  validate_service_cert_duration "${SERVICE_CERT_DURATION}"
  [[ "${CA_IMAGE}" == *:* ]] || fail "CA_IMAGE must include an explicit image tag"
  [[ "${CA_IMAGE}" != *:latest ]] || fail "CA_IMAGE must not use the latest tag"
  resolve_ca_password_file
  validate_var_path "${CA_PASSWORD_FILE}"
  [[ "${CA_ENABLE_ACME}" == "true" || "${CA_ENABLE_ACME}" == "false" ]] || \
    fail "CA_ENABLE_ACME must be either true or false"
  [[ "${CA_PASSWORD_FILE}" == "${CA_DATA_DIR}"/* ]] || \
    fail "CA_PASSWORD_FILE must be located under CA_DATA_DIR so it is mounted into the container"
  if [[ -n "${CA_PASSWORD:-}" ]]; then
    validate_ca_password_value "${CA_PASSWORD}"
  fi
  require_ca_constraint_vars
}

require_ca_constraint_vars() {
  local item ca_name_permitted=0

  if [[ -z "${CA_PERMITTED_DNS_DOMAINS:-}" ]]; then
    [[ -z "${CA_PERMITTED_IP_RANGES:-}" ]] || \
      fail "CA_PERMITTED_IP_RANGES requires CA_PERMITTED_DNS_DOMAINS"
    return 0
  fi

  for item in ${CA_PERMITTED_DNS_DOMAINS}; do
    validate_var_fqdn "${item}"
    [[ "${CA_FQDN}" == "${item}" || "${CA_FQDN}" == *."${item}" ]] && ca_name_permitted=1
  done
  # step-ca issues its own HTTPS certificate and cannot start when its name is not permitted.
  [[ "${ca_name_permitted}" -eq 1 ]] || \
    fail "CA_FQDN ${CA_FQDN} is not covered by CA_PERMITTED_DNS_DOMAINS"
  for item in ${CA_PERMITTED_IP_RANGES:-}; do
    validate_var_cidr "${item}"
  done
}

ca_certificate_is_constrained() {
  openssl x509 -in "$1" -noout -text 2>/dev/null | grep -q 'X509v3 Name Constraints: critical'
}

# An existing CA cannot gain limits in place, so stop instead of implying that it has them.
require_existing_ca_constraints() {
  local cert

  [[ -n "${CA_PERMITTED_DNS_DOMAINS:-}" ]] || return 0
  require_command openssl
  for cert in root_ca.crt intermediate_ca.crt; do
    ca_certificate_is_constrained "${CA_DATA_DIR}/certs/${cert}" || \
      fail "CA_PERMITTED_DNS_DOMAINS is set, but ${CA_DATA_DIR}/certs/${cert} has no name constraints. Limits apply only when a new CA is created. Use an empty CA_DATA_DIR or unset the variable."
  done
}

json_string_list() {
  local item list=""

  for item in "$@"; do
    list+="${list:+, }\"${item}\""
  done
  printf '%s' "${list}"
}

render_constrained_ca_template() {
  local -a domains ranges

  read -r -a domains <<< "${CA_PERMITTED_DNS_DOMAINS}"
  read -r -a ranges <<< "${CA_PERMITTED_IP_RANGES:-}"
  CA_MAX_PATH_LEN="$1"
  CA_PERMITTED_DNS_JSON="$(json_string_list "${domains[@]}")"
  # Name types without a constraint are unrestricted, so exclude all IPs when none are permitted.
  if (( ${#ranges[@]} > 0 )); then
    CA_IP_CONSTRAINT_JSON="\"permittedIPRanges\": [$(json_string_list "${ranges[@]}")]"
  else
    CA_IP_CONSTRAINT_JSON='"excludedIPRanges": ["0.0.0.0/0", "::/0"]'
  fi
  export CA_MAX_PATH_LEN CA_PERMITTED_DNS_JSON CA_IP_CONSTRAINT_JSON
  render_template "${TEMPLATE_DIR}/step-ca-constrained.tpl" "$2"
}

# Replace the certificates from the first start with ones limited to the permitted names.
create_constrained_ca() {
  local staging="${CA_DATA_DIR}/constrained-ca"

  echo "Creating a CA limited to: ${CA_PERMITTED_DNS_DOMAINS} ${CA_PERMITTED_IP_RANGES:-}"
  rm -rf "${staging}"
  install -d -m 0700 -o 1000 -g 1000 "${staging}"
  render_constrained_ca_template 1 "${staging}/root.tpl"
  render_constrained_ca_template 0 "${staging}/intermediate.tpl"
  chown 1000:1000 "${staging}/root.tpl" "${staging}/intermediate.tpl"

  docker run --rm \
    --user 1000:1000 \
    -v "${CA_DATA_DIR}:/home/step" \
    --entrypoint /bin/sh \
    "${CA_IMAGE}" -ec '
      cd /home/step/constrained-ca
      step certificate create "$1 Root CA" root_ca.crt root_ca_key \
        --template root.tpl --set "organization=$1" \
        --not-after 87600h --password-file "$2"
      step certificate create "$1 Intermediate CA" intermediate_ca.crt intermediate_ca_key \
        --template intermediate.tpl --set "organization=$1" \
        --ca root_ca.crt --ca-key root_ca_key --ca-password-file "$2" \
        --not-after 87590h --password-file "$2"
      fingerprint="$(step certificate fingerprint root_ca.crt)"
      sed "s/\"fingerprint\": *\"[0-9a-f]*\"/\"fingerprint\": \"${fingerprint}\"/" \
        /home/step/config/defaults.json > defaults.json
      grep -q "${fingerprint}" defaults.json
      chmod 0600 root_ca.crt intermediate_ca.crt root_ca_key intermediate_ca_key
      mv root_ca_key intermediate_ca_key /home/step/secrets/
      mv defaults.json /home/step/config/defaults.json
      mv intermediate_ca.crt root_ca.crt /home/step/certs/
    ' sh "${CA_NAME}" "${CA_PASSWORD_FILE_IN_CONTAINER}" || \
    fail "Failed to create the constrained CA. Delete the contents of ${CA_DATA_DIR} before retrying."
  rm -rf "${staging}"
  require_existing_ca_constraints
  echo "step-ca does not need ${CA_DATA_DIR}/secrets/root_ca_key at runtime. Move it and a copy of the CA password to offline storage, then delete it from this host."
}

require_ca_remove_vars() {
  local var
  for var in WORKDIR CA_DATA_DIR; do
    [[ -n "${!var:-}" ]] || fail "Missing required variable: $var"
  done

  validate_var_path "${WORKDIR}"
  validate_var_path "${CA_DATA_DIR}"
}

normalize_ca_password_files() {
  local file

  for file in \
    "${CA_PASSWORD_FILE}" \
    "${CA_DATA_DIR}/secrets/password"
  do
    [[ -f "${file}" ]] || continue
    chown 1000:1000 "${file}"
    chmod 0600 "${file}"
  done
}

configure_ca_service_cert_duration() {
  local ca_config="${CA_DATA_DIR}/config/ca.json"
  local attempt

  for attempt in $(seq 1 30); do
    [[ -f "${ca_config}" ]] && break
    sleep 2
  done

  [[ -f "${ca_config}" ]] || \
    fail "step-ca configuration was not created at ${ca_config}."

  echo "Configuring step-ca service certificate duration: ${SERVICE_CERT_DURATION}"
  docker run --rm \
    --user 1000:1000 \
    -v "${CA_DATA_DIR}:/home/step" \
    "${CA_IMAGE}" \
    step ca provisioner update "${CA_PROVISIONER_NAME}" \
      --x509-default-dur="${SERVICE_CERT_DURATION}" \
      --x509-max-dur="${SERVICE_CERT_DURATION}" \
      --ca-config /home/step/config/ca.json || \
    fail "Failed to configure step-ca provisioner certificate duration."
  chown 1000:1000 "${ca_config}"
  chmod 0600 "${ca_config}"
}

do_ca() {
  local password_dir password_value new_ca=0

  require_ca_vars
  if [[ -f "${CA_DATA_DIR}/config/ca.json" ]]; then
    require_existing_ca_constraints
  else
    new_ca=1
  fi
  common_pkgs
  docker_pkgs
  password_dir="$(dirname "${CA_PASSWORD_FILE}")"
  install -d -m 0755 "${WORKDIR}/step-ca"
  # The step-ca container runs as UID 1000 and must be able to initialize this directory.
  install -d -m 0755 -o 1000 -g 1000 "${CA_DATA_DIR}"
  install -d -m 0700 -o 1000 -g 1000 "${password_dir}"

  if [[ -f "${CA_PASSWORD_FILE}" ]]; then
    chmod 600 "${CA_PASSWORD_FILE}"
    echo "Using existing CA password file: ${CA_PASSWORD_FILE}"
  else
    if [[ -n "${CA_PASSWORD:-}" ]]; then
      password_value="${CA_PASSWORD}"
      echo "Materializing CA_PASSWORD to managed file: ${CA_PASSWORD_FILE}"
    else
      echo "CA password input not provided. Generating one..."
      require_command openssl
      password_value="$(openssl rand -base64 32)"
      echo "Generated CA password at: ${CA_PASSWORD_FILE}"
    fi

    install -m 0600 /dev/null "${CA_PASSWORD_FILE}"
    printf '%s\n' "${password_value}" > "${CA_PASSWORD_FILE}"
    chmod 600 "${CA_PASSWORD_FILE}"
  fi
  normalize_ca_password_files

  CA_PASSWORD_FILE_IN_CONTAINER="/home/step/${CA_PASSWORD_FILE#${CA_DATA_DIR}/}"
  if [[ "${CA_ENABLE_ACME}" == "true" ]]; then
    CA_ACME_ENV_BLOCK='      DOCKER_STEPCA_INIT_ACME: "true"'
  else
    CA_ACME_ENV_BLOCK=""
  fi
  export CA_PASSWORD_FILE_IN_CONTAINER CA_ACME_ENV_BLOCK

  render_private_template "${TEMPLATE_DIR}/docker-compose.step-ca.yml.tpl" "${WORKDIR}/step-ca/docker-compose.yml"

  (
    cd "${WORKDIR}/step-ca"
    docker compose down || true
    docker compose up -d
  )
  normalize_ca_password_files
  configure_ca_service_cert_duration
  if [[ "${new_ca}" -eq 1 && -n "${CA_PERMITTED_DNS_DOMAINS:-}" ]]; then
    create_constrained_ca
  fi
  (
    cd "${WORKDIR}/step-ca"
    docker compose restart step-ca
  )
  ufw allow "${CA_PORT}/tcp" || true
}

remove_ca() {
  local runtime_dir="${WORKDIR}/step-ca"
  local compose_file="${runtime_dir}/docker-compose.yml"

  require_ca_remove_vars

  if [[ -f "${compose_file}" ]]; then
    require_command docker
    (
      cd "${runtime_dir}" && docker compose down
    ) || fail "Could not stop the stack in ${runtime_dir}. Runtime files were retained."
  fi

  rm -rf "${runtime_dir}"
  echo "Removed step-ca containers and runtime files. Persistent data in ${CA_DATA_DIR} was preserved."
}
