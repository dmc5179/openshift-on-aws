# How to use the generate_ignition.yaml playbook

## AWS Outposts with `platform: none`

Set `ocp_platform: none` (the legacy `platform` variable remains an alias). The generated
install-config contains `platform: {none: {}}`, with no AWS section or `amiID`; pull secret, mirror
configuration, trust bundle, proxy, FIPS, networking and MTU settings are otherwise unchanged.

The role still removes the control-plane and worker Machine API manifests because CloudFormation
creates those instances, and still rewrites the installer-generated infrastructure ID. It skips the
AWS cloud-CA, credentials and hosted-zone tasks. The default IngressController is written with
`HostNetwork`, one replica per worker, and a worker node selector. The image registry is left at the
platform-none default (`Removed`); provide persistent registry storage later if required.
