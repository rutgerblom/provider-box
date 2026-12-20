server:
    interface: ${UNBOUND_INTERFACE}
    port: ${UNBOUND_PORT}
${UNBOUND_ACCESS_CONTROL}

local-zone: "${SEARCH_DOMAIN}." static

${PROVIDER_BOX_DNS_BLOCK}

${DNS_RECORD_BLOCK}

forward-zone:
    name: "."
    forward-addr: ${UNBOUND_FORWARDER}
