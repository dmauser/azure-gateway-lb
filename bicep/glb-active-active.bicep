// Parameters
@sys.description('VM size, please choose a size which allow 2 NICs.')
param virtualMachineSize string = 'Standard_B2s'

@sys.description('OPN NVA Machine Name')
param virtualMachineName string

@sys.description('Default Temporary Admin username (Used for JumpBox and temporarily deploy FreeBSD VM).')
param TempUsername string

@sys.description('Default Temporary Admin password (Used for JumpBox and temporarily deploy FreeBSD VM).')
@secure()
param TempPassword string

@sys.description('Existing Virtual Network Name')
param existingVirtualNetworkName string

@sys.description('Untrusted-Subnet Address Space')
param existingUntrustedSubnet string

@sys.description('Trusted-Subnet Address Space')
param existingTrustedSubnet string

@sys.description('Specify Public IP SKU either Basic (lowest cost) or Standard (Required for HA LB)')
@allowed([
  'Basic'
  'Standard'
])
param PublicIPAddressSku string = 'Standard'

@sys.description('Deploy Windows VM Trusted Subnet')
param DeployWindows bool = false

@sys.description('Base URI (trailing slash) the NVAs download configureopnsense.sh and the OPNsense config XMLs from at first boot. Must point to pushed code.')
param bootstrapUri string = 'https://raw.githubusercontent.com/dmauser/azure-gateway-lb/main/scripts/'

@sys.description('OPNsense series to install. Must be built on the image FreeBSD major version: 26.7+ for FreeBSD 15.')
param OpnVersion string = '26.7'

@sys.description('Azure WALinuxAgent version (built from source on the NVA).')
param WALinuxVersion string = '2.15.0.1'

@sys.description('OPNsense root password (WebGUI/SSH). Leave empty to keep the default "opnsense" (change it after first login).')
@secure()
param OpnSensePassword string = ''

@sys.description('Accept the FreeBSD marketplace image terms in this subscription as part of the deployment (same as az vm image terms accept). Needs subscription-scope deploy permission; set false if already accepted.')
param AcceptFreeBSDTerms bool = true

// Variables
// FreeBSD image — same as dmauser/opnazure (master). Constraints:
// - opnsense-bootstrap only installs an OPNsense series built on the VM's FreeBSD
//   major version: FreeBSD 15 -> OPNsense 26.7+.
// - Use a current minor release: on first boot the image runs freebsd-update before
//   the Azure agent reports ready; an EOL image times out (OSProvisioningTimedOut).
// - The image Python must be < 3.12 for CustomScriptForLinux 1.x (FreeBSD 15.1 ships 3.11).
var freebsdImage = {
  publisher: 'freebsd'
  offer: 'freebsd-15_1'
  sku: '15_1-release-amd64-gen2-zfs'
}
var OpnSensePasswordB64 = empty(OpnSensePassword) ? '' : base64(OpnSensePassword)
var VMOPNsensePrimaryName = '${virtualMachineName}-primary'
var VMOPNsenseSecondaryName = '${virtualMachineName}-secondary'
var publicIPAddressName = '${externalLoadBalanceName}-pip'
var networkSecurityGroupName = '${virtualMachineName}-NSG'
var externalLoadBalanceName = 'provider-nva-elb'
var externalLoadBalanceFIPConfName = 'FW'
var externalLoadBalanceBAPName = 'OPNsense'
var externalLoadBalanceProbeName = 'HTTPs'
var externalLoadBalanceOutRuleName = 'OutBound-OPNSense'
var externalLoadBalanceNatRuleName1 = 'primary-nva-mgmt'
var externalLoadBalanceNatRuleName2 = 'scondary-nva-mgmt'
var internalLoadBalanceName = 'provider-nva-glb'
var internalLoadBalanceFIPConfName = 'FW'
var internalLoadBalanceBAPName = 'OPNSense'
var internalLoadBalanceProbeName = 'HTTPs'
var internalLoadBalancingRuleName = 'GWLB-HA-Port-Rule'

var winvmName = 'provider-win11'
var winvmnetworkSecurityGroupName = '${winvmName}-NSG'
var winvmpublicipName = '${winvmName}-PublicIP'

// Resources
// Create NSG
module nsgopnsense 'modules/vnet/nsg.bicep' = {
  name: networkSecurityGroupName
  params: {
    nsgName: networkSecurityGroupName
    securityRules: [
      {
        name: 'In-Any'
        properties: {
          priority: 4096
          sourceAddressPrefix: '*'
          protocol: '*'
          destinationPortRange: '*'
          access: 'Allow'
          direction: 'Inbound'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
        }
      }
      {
        name: 'Out-Any'
        properties: {
          priority: 4096
          sourceAddressPrefix: '*'
          protocol: '*'
          destinationPortRange: '*'
          access: 'Allow'
          direction: 'Outbound'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
        }
      }
    ]
  }
}

// Create OPNsense Public IP
module publicip 'modules/vnet/publicip.bicep' = {
  name: publicIPAddressName
  params: {
    publicipName: publicIPAddressName
    publicipproperties: {
      publicIPAllocationMethod: 'Static'
    }
    publicipsku: {
      name: PublicIPAddressSku
      tier: 'Regional'
    }
  }
}

// Build reference of existing subnets
resource untrustedSubnet 'Microsoft.Network/virtualNetworks/subnets@2023-09-01' existing = {
  name: '${existingVirtualNetworkName}/${existingUntrustedSubnet}'
}

resource trustedSubnet 'Microsoft.Network/virtualNetworks/subnets@2023-09-01' existing = {
  name: '${existingVirtualNetworkName}/${existingTrustedSubnet}'
}

// Static addressing in the trusted subnet. The GLB frontend and both NVA trusted NICs are
// pinned (no reliance on DHCP allocation order), because the OPNsense configs need them:
// VXLAN local/remote endpoints and the HA sync peer.
// cidrHost(prefix, 0) is the first usable host = Azure gateway (.1 of the subnet);
// Azure reserves hosts 0-2 (.1-.3), so the first assignable address is cidrHost(prefix, 3).
// Example 10.0.0.32/27: gateway 10.0.0.33, GLB 10.0.0.36, primary 10.0.0.37, secondary 10.0.0.38.
var trustedSubnetPrefix = contains(trustedSubnet.properties, 'addressPrefixes') ? trustedSubnet.properties.addressPrefixes[0] : trustedSubnet.properties.addressPrefix
var trustedGateway = cidrHost(trustedSubnetPrefix, 0)
var glbFrontendIP = cidrHost(trustedSubnetPrefix, 3)
var primaryTrustedIP = cidrHost(trustedSubnetPrefix, 4)
var secondaryTrustedIP = cidrHost(trustedSubnetPrefix, 5)

// Accept the FreeBSD marketplace terms (subscription scope): read the current agreement,
// then send it back with accepted = true (same as az vm image terms accept).
module freebsdTermsRead 'modules/marketplace/terms-read.bicep' = if (AcceptFreeBSDTerms) {
  name: 'freebsd-terms-read-${uniqueString(resourceGroup().id)}'
  scope: subscription()
  params: {
    publisher: freebsdImage.publisher
    product: freebsdImage.offer
    plan: freebsdImage.sku
  }
}

module freebsdTermsAccept 'modules/marketplace/terms-accept.bicep' = if (AcceptFreeBSDTerms) {
  name: 'freebsd-terms-accept-${uniqueString(resourceGroup().id)}'
  scope: subscription()
  params: {
    publisher: freebsdImage.publisher
    product: freebsdImage.offer
    plan: freebsdImage.sku
    current: AcceptFreeBSDTerms ? freebsdTermsRead!.outputs.properties : {}
  }
}

// External Load Balancer
module elb 'modules/vnet/lb.bicep' = {
  name: externalLoadBalanceName
  params: {
    lbName: externalLoadBalanceName
    frontendIPConfigurations: [
      {
        name: externalLoadBalanceFIPConfName
        properties: {
          publicIPAddress: {
            id: publicip.outputs.publicipId
          }
        }
      }
    ]
    backendAddressPools: [
      {
        name: externalLoadBalanceBAPName
      }
    ]
    probe: [
      {
        name: externalLoadBalanceProbeName
        properties: {
          port: 443
          protocol: 'Tcp'
          intervalInSeconds: 5
          numberOfProbes: 2
        }
      }
    ]
    inboundNatRules: [
      {
        name: externalLoadBalanceNatRuleName1
        properties: {
          frontendPort: 50443
          backendPort: 443
          protocol: 'Tcp'
          frontendIPConfiguration: {
            id: resourceId('Microsoft.Network/loadBalancers/frontendIPConfigurations', externalLoadBalanceName, externalLoadBalanceFIPConfName)
          }
        }
      }
      {
        name: externalLoadBalanceNatRuleName2
        properties: {
          frontendPort: 50444
          backendPort: 443
          protocol: 'Tcp'
          frontendIPConfiguration: {
            id: resourceId('Microsoft.Network/loadBalancers/frontendIPConfigurations', externalLoadBalanceName, externalLoadBalanceFIPConfName)
          }
        }
      }
    ]
    outboundRules: [
      {
        name: externalLoadBalanceOutRuleName
        properties: {
          allocatedOutboundPorts: 0
          idleTimeoutInMinutes: 4
          enableTcpReset: true
          backendAddressPool: {
            id: resourceId('Microsoft.Network/loadBalancers/backendAddressPools', externalLoadBalanceName, externalLoadBalanceBAPName)
          }
          frontendIPConfigurations: [
            {
              id: resourceId('Microsoft.Network/loadBalancers/frontendIPConfigurations', externalLoadBalanceName, externalLoadBalanceFIPConfName)
            }
          ]
          protocol: 'All'
        }
      }
    ]
  }
}

// Gateway Load Balancer
module ilb 'modules/vnet/lb.bicep' = {
  name: internalLoadBalanceName
  params: {
    lbName: internalLoadBalanceName
    skuname: 'Gateway'
    frontendIPConfigurations: [
      {
        name: internalLoadBalanceFIPConfName
        properties: {
          privateIPAllocationMethod: 'Static'
          privateIPAddress: glbFrontendIP
          subnet: {
            id: trustedSubnet.id
          }
          privateIPAddressVersion: 'IPv4'
        }
      }
    ]
    backendAddressPools: [
      {
        name: internalLoadBalanceBAPName
        properties: {
          tunnelInterfaces: [
            {
              port: 10800
              identifier: 800
              protocol: 'VXLAN'
              type: 'Internal'
            }
            {
              port: 10801
              identifier: 801
              protocol: 'VXLAN'
              type: 'External'
            }
          ]
        }
      }
    ]
    loadBalancingRules: [
      {
        name: internalLoadBalancingRuleName
        properties: {
          frontendPort: 0
          backendPort: 0
          protocol: 'All'
          frontendIPConfiguration: {
            id: resourceId('Microsoft.Network/loadBalancers/frontendIPConfigurations', internalLoadBalanceName, internalLoadBalanceFIPConfName)
          }
          disableOutboundSnat: true
          backendAddressPool: {
            id: resourceId('Microsoft.Network/loadBalancers/backendAddressPools', internalLoadBalanceName, internalLoadBalanceBAPName)
          }
          backendAddressPools: [
            {
              id: resourceId('Microsoft.Network/loadBalancers/backendAddressPools', internalLoadBalanceName, internalLoadBalanceBAPName)
            }
          ]
          probe: {
            id: resourceId('Microsoft.Network/loadBalancers/probes', internalLoadBalanceName, internalLoadBalanceProbeName)
          }
        }
      }
    ]
    probe: [
      {
        name: internalLoadBalanceProbeName
        properties: {
          port: 443
          protocol: 'Tcp'
          intervalInSeconds: 5
          numberOfProbes: 2
        }
      }
    ]
  }
}

// Create OPNsense NVAs (identical config apart from role, IP and HA sync direction)

module opnSenseSecondary 'modules/VM/opnsense-vm-active-active.bicep' = {
  name: VMOPNsenseSecondaryName
  params: {
    TempPassword: TempPassword
    TempUsername: TempUsername
    trustedSubnetId: trustedSubnet.id
    untrustedSubnetId: untrustedSubnet.id
    virtualMachineSize: virtualMachineSize
    freebsdImage: freebsdImage
    trustedGateway: trustedGateway
    glbIP: glbFrontendIP
    bootstrapUri: bootstrapUri
    OpnVersion: OpnVersion
    WALinuxVersion: WALinuxVersion
    OpnSensePasswordB64: OpnSensePasswordB64
    virtualMachineName: VMOPNsenseSecondaryName
    nsgId: nsgopnsense.outputs.nsgID
    ExternalLoadBalancerBackendAddressPoolId: elb.outputs.backendAddressPools[0].id
    InternalLoadBalancerBackendAddressPoolId: ilb.outputs.backendAddressPools[0].id
    ExternalloadBalancerInboundNatRulesId: elb.outputs.inboundNatRules[1].id
    role: 'Secondary'
    trustedIP: secondaryTrustedIP
    peerIP: primaryTrustedIP
  }
  dependsOn: [
    freebsdTermsAccept
  ]
}

module opnSensePrimary 'modules/VM/opnsense-vm-active-active.bicep' = {
  name: VMOPNsensePrimaryName
  params: {
    TempPassword: TempPassword
    TempUsername: TempUsername
    trustedSubnetId: trustedSubnet.id
    untrustedSubnetId: untrustedSubnet.id
    virtualMachineSize: virtualMachineSize
    freebsdImage: freebsdImage
    trustedGateway: trustedGateway
    glbIP: glbFrontendIP
    bootstrapUri: bootstrapUri
    OpnVersion: OpnVersion
    WALinuxVersion: WALinuxVersion
    OpnSensePasswordB64: OpnSensePasswordB64
    virtualMachineName: VMOPNsensePrimaryName
    nsgId: nsgopnsense.outputs.nsgID
    ExternalLoadBalancerBackendAddressPoolId: elb.outputs.backendAddressPools[0].id
    InternalLoadBalancerBackendAddressPoolId: ilb.outputs.backendAddressPools[0].id
    ExternalloadBalancerInboundNatRulesId: elb.outputs.inboundNatRules[0].id
    role: 'Primary'
    trustedIP: primaryTrustedIP
    peerIP: secondaryTrustedIP
  }
  dependsOn: [
    freebsdTermsAccept
  ]
}

// Windows11 Client Resources
module nsgwinvm 'modules/vnet/nsg.bicep' = if (DeployWindows) {
  name: winvmnetworkSecurityGroupName
  params: {
    nsgName: winvmnetworkSecurityGroupName
    securityRules: [
      {
        name: 'RDP'
        properties: {
          priority: 4096
          sourceAddressPrefix: '*'
          protocol: 'Tcp'
          destinationPortRange: '3389'
          access: 'Allow'
          direction: 'Inbound'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
        }
      }
      {
        name: 'Out-Any'
        properties: {
          priority: 4096
          sourceAddressPrefix: '*'
          protocol: '*'
          destinationPortRange: '*'
          access: 'Allow'
          direction: 'Outbound'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
        }
      }
    ]
  }
}

module winvmpublicip 'modules/vnet/publicip.bicep' = if (DeployWindows) {
  name: winvmpublicipName
  params: {
    publicipName: winvmpublicipName
    publicipproperties: {
      publicIPAllocationMethod: 'Static'
    }
    publicipsku: {
      name: PublicIPAddressSku
      tier: 'Regional'
    }
  }
}

resource nsgwinvmexist 'Microsoft.Network/networkSecurityGroups@2023-09-01' existing = {
  name: winvmnetworkSecurityGroupName
}

resource winvmpublicipexist 'Microsoft.Network/publicIPAddresses@2023-09-01' existing = {
  name: winvmpublicipName
}
module winvm 'modules/VM/windows11-vm.bicep' = if (DeployWindows) {
  name: winvmName
  params: {
    nsgId: nsgwinvmexist.id
    publicIPId: winvmpublicipexist.id
    TempPassword: TempPassword
    TempUsername: TempUsername
    trustedSubnetId: trustedSubnet.id
    virtualMachineName: winvmName
    virtualMachineSize: 'Standard_B4ms'
  }
  dependsOn: [
    nsgwinvm
    winvmpublicip
  ]
}

// Outputs — consumed by deploy.azcli for connectivity checks and GLB chain validation.
output providerElbPublicIpName string = publicIPAddressName
output glbFrontendIP string = glbFrontendIP
output primaryTrustedIP string = primaryTrustedIP
output secondaryTrustedIP string = secondaryTrustedIP
