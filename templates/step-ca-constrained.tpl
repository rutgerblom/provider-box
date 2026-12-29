{
  "subject": {
    "organization": {{ toJson .Insecure.User.organization }},
    "commonName": {{ toJson .Subject.CommonName }}
  },
  "keyUsage": ["certSign", "crlSign"],
  "basicConstraints": {
    "isCA": true,
    "maxPathLen": ${CA_MAX_PATH_LEN}
  },
  "nameConstraints": {
    "critical": true,
    "permittedDNSDomains": [${CA_PERMITTED_DNS_JSON}],
    ${CA_IP_CONSTRAINT_JSON}
  }
}
