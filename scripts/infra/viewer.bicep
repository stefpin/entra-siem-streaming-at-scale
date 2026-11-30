// Entra-to-SIEM streaming demo - viewing VM in Azure Southeast Asia.
// Bastion Developer (free, browser-only) is not offered in Indonesia Central, so the VM lives in
// Southeast Asia and reaches the Indonesia Central event hub privately through a private endpoint.
// The VM has a public IP for outbound internet only (Azure portal); its network security group allows
// no inbound traffic from the internet.
targetScope = 'resourceGroup'

@description('Region for the viewing VM and Bastion Developer.')
param location string = 'southeastasia'

@description('Short prefix used in resource names.')
param prefix string = 'esd'

@description('Tags applied to every resource.')
param tags object = {}

@description('Resource ID of the Event Hubs namespace (output eventHubsNamespaceId of main.bicep).')
param eventHubsNamespaceId string

@description('Local administrator name of the VM.')
param adminUsername string = 'azadmin'

@description('Local administrator password of the VM (stored in ENVIRONMENT.txt).')
@secure()
param adminPassword string

@description('VM size. Standard_D2s_v5 is used because B-series capacity can be short in some regions.')
param vmSize string = 'Standard_D2s_v5'

@description('Windows 11 image SKU. win11-24h2-pro is blocked after 20 Jan 2027; use 26H2.')
param windowsImageSku string = 'win11-26h2-pro'

var names = {
  vnet: 'vnet-${prefix}-viewer'
  nsg: 'nsg-${prefix}-viewer'
  pe: 'pe-${prefix}-evhns'
  pip: 'pip-${prefix}-viewer'
  nic: 'nic-${prefix}-viewer'
  vm: 'vm-${prefix}-viewer'
  bastion: 'bas-${prefix}-viewer'
}
var vmSubnetId = resourceId('Microsoft.Network/virtualNetworks/subnets', names.vnet, 'snet-vm')
var peSubnetId = resourceId('Microsoft.Network/virtualNetworks/subnets', names.vnet, 'snet-pe')

resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: names.nsg
  location: location
  tags: tags
  properties: {
    securityRules: []
  }
}

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: names.vnet
  location: location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: [
        '10.251.0.0/24'
      ]
    }
    subnets: [
      {
        name: 'snet-vm'
        properties: {
          addressPrefix: '10.251.0.0/26'
          networkSecurityGroup: {
            id: nsg.id
          }
        }
      }
      {
        name: 'snet-pe'
        properties: {
          addressPrefix: '10.251.0.64/27'
          networkSecurityGroup: {
            id: nsg.id
          }
          privateEndpointNetworkPolicies: 'Disabled'
        }
      }
    ]
  }
}

resource dnsZone 'Microsoft.Network/privateDnsZones@2024-06-01' = {
  name: 'privatelink.servicebus.windows.net'
  location: 'global'
  tags: tags
}

resource dnsLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = {
  parent: dnsZone
  name: 'link-${prefix}-viewer'
  location: 'global'
  tags: tags
  properties: {
    virtualNetwork: {
      id: vnet.id
    }
    registrationEnabled: false
  }
}

resource pe 'Microsoft.Network/privateEndpoints@2024-05-01' = {
  name: names.pe
  location: location
  tags: tags
  properties: {
    subnet: {
      id: peSubnetId
    }
    privateLinkServiceConnections: [
      {
        name: 'evhns'
        properties: {
          privateLinkServiceId: eventHubsNamespaceId
          groupIds: [
            'namespace'
          ]
        }
      }
    ]
  }
  dependsOn: [
    vnet
  ]
}

resource peDns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-05-01' = {
  parent: pe
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'servicebus'
        properties: {
          privateDnsZoneId: dnsZone.id
        }
      }
    ]
  }
}

resource pip 'Microsoft.Network/publicIPAddresses@2024-05-01' = {
  name: names.pip
  location: location
  tags: tags
  sku: {
    name: 'Standard'
  }
  properties: {
    publicIPAllocationMethod: 'Static'
  }
}

resource nic 'Microsoft.Network/networkInterfaces@2024-05-01' = {
  name: names.nic
  location: location
  tags: tags
  properties: {
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          subnet: {
            id: vmSubnetId
          }
          privateIPAllocationMethod: 'Dynamic'
          publicIPAddress: {
            id: pip.id
          }
        }
      }
    ]
  }
  dependsOn: [
    vnet
  ]
}

resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: names.vm
  location: location
  tags: tags
  properties: {
    hardwareProfile: {
      vmSize: vmSize
    }
    licenseType: 'Windows_Client'
    securityProfile: {
      securityType: 'TrustedLaunch'
      uefiSettings: {
        secureBootEnabled: true
        vTpmEnabled: true
      }
    }
    storageProfile: {
      imageReference: {
        publisher: 'MicrosoftWindowsDesktop'
        offer: 'windows-11'
        sku: windowsImageSku
        version: 'latest'
      }
      osDisk: {
        name: 'osdisk-${prefix}-viewer'
        createOption: 'FromImage'
        deleteOption: 'Delete'
        diskSizeGB: 128
        managedDisk: {
          storageAccountType: 'StandardSSD_LRS'
        }
      }
    }
    osProfile: {
      computerName: 'esd-viewer'
      adminUsername: adminUsername
      adminPassword: adminPassword
      windowsConfiguration: {
        enableAutomaticUpdates: true
        provisionVMAgent: true
        timeZone: 'SE Asia Standard Time'
      }
    }
    networkProfile: {
      networkInterfaces: [
        {
          id: nic.id
          properties: {
            deleteOption: 'Delete'
          }
        }
      ]
    }
    diagnosticsProfile: {
      bootDiagnostics: {
        enabled: true
      }
    }
  }
}

resource bastion 'Microsoft.Network/bastionHosts@2024-05-01' = {
  name: names.bastion
  location: location
  tags: tags
  sku: {
    name: 'Developer'
  }
  properties: {
    virtualNetwork: {
      id: vnet.id
    }
  }
}

output vmName string = vm.name
output vmPublicIp string = pip.properties.ipAddress
output privateEndpointName string = pe.name
output bastionName string = bastion.name
