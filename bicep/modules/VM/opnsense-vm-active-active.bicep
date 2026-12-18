// OPNsense NVA (one VM) behind the provider Gateway Load Balancer.
//
// Same build method as dmauser/opnazure (master): a FreeBSD 15.1 marketplace VM is
// converted in place to OPNsense with opnsense-bootstrap, run by the Custom Script
// extension. Constraints learned from real deployments (see dmauser/opnazure CLAUDE.md):
//   - FreeBSD only supports CustomScriptForLinux 1.x (Microsoft.OSTCExtensions).
//   - No fileUris: the 1.x extension opens downloaded files with mode 'rU', which
//     Python >= 3.11 rejects. The command fetches the script itself.
//   - The extension runs commandToExecute without a shell (shlex.split), so shell
//     syntax needs the /bin/sh -c '...' wrapper, and every argument is quoted so an
//     empty value keeps its position.

param untrustedSubnetId string
param trustedSubnetId string
param virtualMachineName string
param virtualMachineSize string
param TempUsername string
@secure()
param TempPassword string
param nsgId string
param ExternalLoadBalancerBackendAddressPoolId string
param InternalLoadBalancerBackendAddressPoolId string
param ExternalloadBalancerInboundNatRulesId string

@sys.description('FreeBSD marketplace image: publisher, offer, sku.')
param freebsdImage object

@sys.description('NVA role: Primary or Secondary.')
@allowed([
  'Primary'
  'Secondary'
])
param role string

@sys.description('Static private IP of the trusted (internal) NIC. Also the local VXLAN tunnel endpoint.')
param trustedIP string

@sys.description('Trusted subnet gateway (first host of the subnet).')
param trustedGateway string

@sys.description('Gateway Load Balancer frontend IP (VXLAN remote endpoint).')
param glbIP string

@sys.description('Peer NVA trusted IP (HA sync target, used by the Primary only).')
param peerIP string = ''

@sys.description('Base URI (trailing slash) the VM downloads configureopnsense.sh and the config XMLs from.')
param bootstrapUri string

@sys.description('OPNsense series installed by opnsense-bootstrap (must be built on the image FreeBSD major version).')
param OpnVersion string

@sys.description('WALinuxAgent version built from source on the VM.')
param WALinuxVersion string

@sys.description('Base64 of the OPNsense root password. Empty keeps the default (opnsense).')
@secure()
param OpnSensePasswordB64 string = ''

var untrustedNicName = '${virtualMachineName}-untrusted-nic'
var trustedNicName = '${virtualMachineName}-trusted-nic'
var scriptName = 'configureopnsense.sh'

resource untrustedNic 'Microsoft.Network/networkInterfaces@2024-05-01' = {
  name: untrustedNicName
  location: resourceGroup().location
  properties: {
    enableIPForwarding: true
    networkSecurityGroup: {
      id: nsgId
    }
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          subnet: {
            id: untrustedSubnetId
          }
          privateIPAllocationMethod: 'Dynamic'
          loadBalancerBackendAddressPools: [
            {
              id: ExternalLoadBalancerBackendAddressPoolId
            }
          ]
          loadBalancerInboundNatRules: [
            {
              id: ExternalloadBalancerInboundNatRulesId
            }
          ]
        }
      }
    ]
  }
}

resource trustedNic 'Microsoft.Network/networkInterfaces@2024-05-01' = {
  name: trustedNicName
  location: resourceGroup().location
  properties: {
    enableIPForwarding: true
    networkSecurityGroup: {
      id: nsgId
    }
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          subnet: {
            id: trustedSubnetId
          }
          // Static: the VXLAN local endpoint and the peer's HA sync target are baked
          // into the OPNsense config, so the address must be known at deploy time.
          privateIPAllocationMethod: 'Static'
          privateIPAddress: trustedIP
          loadBalancerBackendAddressPools: [
            {
              id: InternalLoadBalancerBackendAddressPoolId
            }
          ]
        }
      }
    ]
  }
}

resource OPNsense 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: virtualMachineName
  location: resourceGroup().location
  plan: {
    name: freebsdImage.sku
    publisher: freebsdImage.publisher
    product: freebsdImage.offer
  }
  properties: {
    osProfile: {
      computerName: virtualMachineName
      adminUsername: TempUsername
      adminPassword: TempPassword
    }
    hardwareProfile: {
      vmSize: virtualMachineSize
    }
    diagnosticsProfile: {
      bootDiagnostics: {
        enabled: true // managed storage; required for Serial Console
      }
    }
    storageProfile: {
      osDisk: {
        createOption: 'FromImage'
      }
      imageReference: {
        publisher: freebsdImage.publisher
        offer: freebsdImage.offer
        sku: freebsdImage.sku
        version: 'latest'
      }
    }
    networkProfile: {
      networkInterfaces: [
        {
          id: untrustedNic.id
          properties: {
            primary: true
          }
        }
        {
          id: trustedNic.id
          properties: {
            primary: false
          }
        }
      ]
    }
    // No securityProfile: the FreeBSD marketplace images do not support Trusted Launch.
  }
}

// Positional arguments of configureopnsense.sh (keep in sync with the script):
//   1 URI  2 OpnVersion  3 WALinuxVersion  4 Role  5 TrustedGW  6 LocalIP  7 GLB IP  8 PeerIP  9 PasswordB64
resource vmext 'Microsoft.Compute/virtualMachines/extensions@2024-07-01' = {
  parent: OPNsense
  name: 'CustomScript'
  location: resourceGroup().location
  properties: {
    publisher: 'Microsoft.OSTCExtensions'
    type: 'CustomScriptForLinux'
    typeHandlerVersion: '1.5'
    autoUpgradeMinorVersion: false
    settings: {}
    protectedSettings: {
      commandToExecute: '/bin/sh -c \'fetch -q "${bootstrapUri}${scriptName}" && exec sh "${scriptName}" "${bootstrapUri}" "${OpnVersion}" "${WALinuxVersion}" "${role}" "${trustedGateway}" "${trustedIP}" "${glbIP}" "${peerIP}" "${OpnSensePasswordB64}"\''
    }
  }
}

output untrustedNicIP string = untrustedNic.properties.ipConfigurations[0].properties.privateIPAddress
output trustedNicIP string = trustedNic.properties.ipConfigurations[0].properties.privateIPAddress
