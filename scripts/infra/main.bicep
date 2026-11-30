// Entra-to-SIEM streaming demo - core resources (Event Hubs, Azure Data Explorer, Container Apps, monitoring).
// Entra ID diagnostic setting -> Event Hubs (entra-logs) -> Azure Data Explorer (stand-in for Cortex XSIAM).
// Also deploys the synthetic load generator (Container App) and the latency canary (Container Apps job), and the
// subnet and consumer group used by the Demo Control Center web app (webapp.bicep).
// Every resource uses managed identities; no keys or secrets are created.
targetScope = 'resourceGroup'

@description('Region for the core resources.')
param location string = 'indonesiacentral'

@description('Short prefix used in resource names.')
param prefix string = 'esd'

@description('Tags applied to every resource.')
param tags object = {}

@description('Object ID of the presenter. Gets read access to the events in the hub (Event Hubs Data Explorer).')
param presenterObjectId string

@description('User principal name of the presenter (the account that deploys). Gets AllDatabasesAdmin on the ADX cluster, which the database setup script needs for the managed identity policy.')
param presenterUpn string

@description('Entra tenant domain of the demo users, for example contoso.onmicrosoft.com.')
param tenantDomain string

@description('Application (client) ID of the canary app registration. Empty = do not deploy the canary job yet.')
param canaryAppId string = ''

@description('generator.py, gzip-compressed and base64-encoded.')
param generatorCodeGz string

@description('canary.py, gzip-compressed and base64-encoded.')
param canaryCodeGz string

@description('templates.json, gzip-compressed and base64-encoded. Empty = built-in templates.')
param templatesGz string = ''

@description('Synthetic load for all generator replicas together, in decimal GB per day. 0 = idle.')
param generatorDailyGb int = 18

@description('Load shape: profile (replays trafficProfile, a 24-hour reference curve), flat, or diurnal (a simple built-in curve).')
@allowed([
  'profile'
  'flat'
  'diurnal'
])
param generatorShape string = 'profile'

@description('The reference day as comma-separated values from 00:00 local time, evenly spaced (config/traffic-profile.json).')
param trafficProfile string = ''

@description('Catch-up bursts: pause every N minutes (0 = no bursts), then send burstFactor times the rate until made up.')
@minValue(0)
@maxValue(1440)
param burstEveryMin int = 0

@description('Minutes past each burst period at which the pause starts.')
param burstOffsetMin int = 20

@description('Length of the pause before a catch-up burst, in seconds.')
param burstPauseSec int = 180

@description('Rate multiplier while catching up after a pause.')
param burstFactor string = '2.0'

@description('Bytes of Entra records per Event Hubs event (the reference tenant\'s events average 73 KB).')
param generatorEventBytes int = 73000

@description('Sender threads per generator replica.')
@minValue(1)
@maxValue(16)
param generatorThreads int = 4

@description('Number of generator replicas.')
@minValue(1)
@maxValue(12)
param generatorReplicas int = 1

@description('vCPU per generator replica (Container Apps consumption combinations).')
@allowed([
  '0.25'
  '0.5'
  '1.0'
  '2.0'
])
param generatorCpu string = '0.5'

@description('Memory per generator replica; must match the vCPU (0.25=0.5Gi, 0.5=1Gi, 1.0=2Gi, 2.0=4Gi).')
@allowed([
  '0.5Gi'
  '1Gi'
  '2Gi'
  '4Gi'
])
param generatorMemory string = '1Gi'

@description('Load mode label written to the generator ledger.')
param loadMode string = 'light'

@description('ADX engine node size. Indonesia Central offers production sizes only.')
param adxSku string = 'Standard_E2ads_v5'

@description('ADX engine node count (2 for the light mode, 8 for the real-volume modes).')
@minValue(2)
@maxValue(16)
param adxNodes int = 2

@description('Event Hubs throughput units set now (auto-inflate can raise it up to ehMaxTu).')
@minValue(1)
@maxValue(40)
param ehBaseTu int = 2

@description('Auto-inflate ceiling for Event Hubs throughput units.')
@minValue(1)
@maxValue(40)
param ehMaxTu int = 10

@description('Public IP addresses allowed through the hub firewall, for example Cortex XSIAM data collection (docs/SIEM-INTEGRATION.md).')
param ehAllowedIps array = []

var suffix = take(uniqueString(resourceGroup().id), 5)
var names = {
  vnet: 'vnet-${prefix}-core'
  nsg: 'nsg-${prefix}-aca'
  nsgApp: 'nsg-${prefix}-app'
  nat: 'nat-${prefix}-core'
  natPip: 'pip-${prefix}-nat'
  law: 'log-${prefix}-core'
  ehns: 'evhns-${prefix}-entra-${suffix}'
  hub: 'entra-logs'
  adx: 'adx${prefix}${suffix}'
  db: 'entra_siem'
  env: 'cae-${prefix}-core'
  idGen: 'id-${prefix}-generator'
  idCanary: 'id-${prefix}-canary'
  gen: 'ca-${prefix}-generator'
  canary: 'caj-${prefix}-canary'
}
var image = 'mcr.microsoft.com/azurelinux/base/python:3.12'
// The container image has only Python. The app code arrives gzip+base64 in APP_GZ_B64 and runs from memory.
var bootstrap = 'import base64,gzip,os;exec(compile(gzip.decompress(base64.b64decode(os.environ["APP_GZ_B64"])).decode(),"app.py","exec"))'
var roleIds = {
  ehDataReceiver: 'a638d3c7-ab3a-418d-83e6-5f17a39d4fde'
  ehDataSender: '2b629674-e913-4c01-ae53-ef4638d8f975'
}
var acaSubnetId = resourceId('Microsoft.Network/virtualNetworks/subnets', names.vnet, 'snet-aca')
// The Demo Control Center (App Service, webapp.bicep) joins this subnet to reach the hub.
var appSubnetId = resourceId('Microsoft.Network/virtualNetworks/subnets', names.vnet, 'snet-app')

// ---------------------------------------------------------------- network
resource natPip 'Microsoft.Network/publicIPAddresses@2024-05-01' = {
  name: names.natPip
  location: location
  tags: tags
  sku: {
    name: 'Standard'
  }
  properties: {
    publicIPAllocationMethod: 'Static'
  }
}

resource nat 'Microsoft.Network/natGateways@2024-05-01' = {
  name: names.nat
  location: location
  tags: tags
  sku: {
    name: 'Standard'
  }
  properties: {
    idleTimeoutInMinutes: 4
    publicIpAddresses: [
      {
        id: natPip.id
      }
    ]
  }
}

resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: names.nsg
  location: location
  tags: tags
  properties: {
    securityRules: []
  }
}

resource nsgApp 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: names.nsgApp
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
        '10.250.0.0/24'
      ]
    }
    subnets: [
      {
        name: 'snet-aca'
        properties: {
          addressPrefix: '10.250.0.0/27'
          networkSecurityGroup: {
            id: nsg.id
          }
          natGateway: {
            id: nat.id
          }
          serviceEndpoints: [
            {
              service: 'Microsoft.EventHub'
            }
          ]
          delegations: [
            {
              name: 'aca'
              properties: {
                serviceName: 'Microsoft.App/environments'
              }
            }
          ]
        }
      }
      {
        name: 'snet-app'
        properties: {
          addressPrefix: '10.250.0.32/27'
          networkSecurityGroup: {
            id: nsgApp.id
          }
          natGateway: {
            id: nat.id
          }
          serviceEndpoints: [
            {
              service: 'Microsoft.EventHub'
            }
          ]
          delegations: [
            {
              name: 'webapp'
              properties: {
                serviceName: 'Microsoft.Web/serverFarms'
              }
            }
          ]
        }
      }
    ]
  }
}

// ---------------------------------------------------------------- monitoring
resource law 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: names.law
  location: location
  tags: tags
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: 30
    workspaceCapping: {
      dailyQuotaGb: 1
    }
  }
}

// ---------------------------------------------------------------- identities
resource idGen 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: names.idGen
  location: location
  tags: tags
}

resource idCanary 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: names.idCanary
  location: location
  tags: tags
}

// ---------------------------------------------------------------- Event Hubs
resource ehns 'Microsoft.EventHub/namespaces@2024-01-01' = {
  name: names.ehns
  location: location
  tags: tags
  sku: {
    name: 'Standard'
    tier: 'Standard'
    capacity: ehBaseTu
  }
  properties: {
    isAutoInflateEnabled: true
    maximumThroughputUnits: ehMaxTu
    disableLocalAuth: true
    minimumTlsVersion: '1.2'
    publicNetworkAccess: 'Enabled'
  }
}

resource hub 'Microsoft.EventHub/namespaces/eventhubs@2024-01-01' = {
  parent: ehns
  name: names.hub
  properties: {
    partitionCount: 32
    retentionDescription: {
      cleanupPolicy: 'Delete'
      retentionTimeInHours: 168
    }
  }
}

resource cgAdx 'Microsoft.EventHub/namespaces/eventhubs/consumergroups@2024-01-01' = {
  parent: hub
  name: 'adx'
  properties: {
    userMetadata: 'Azure Data Explorer stand-in for Cortex XSIAM'
  }
}

resource cgXsiam 'Microsoft.EventHub/namespaces/eventhubs/consumergroups@2024-01-01' = {
  parent: hub
  name: 'xsiam'
  properties: {
    userMetadata: 'Reserved for Cortex XSIAM - not used yet'
  }
}

resource cgViewer 'Microsoft.EventHub/namespaces/eventhubs/consumergroups@2024-01-01' = {
  parent: hub
  name: 'viewer'
  properties: {
    userMetadata: 'Demo Control Center: short on-demand look inside the hub'
  }
}

resource ehRules 'Microsoft.EventHub/namespaces/networkRuleSets@2024-01-01' = {
  parent: ehns
  name: 'default'
  properties: {
    publicNetworkAccess: 'Enabled'
    defaultAction: 'Deny'
    trustedServiceAccessEnabled: true
    virtualNetworkRules: [
      {
        subnet: {
          id: acaSubnetId
        }
        ignoreMissingVnetServiceEndpoint: false
      }
      {
        subnet: {
          id: appSubnetId
        }
        ignoreMissingVnetServiceEndpoint: false
      }
    ]
    ipRules: [for ip in ehAllowedIps: {
      ipMask: ip
      action: 'Allow'
    }]
  }
  dependsOn: [
    vnet
  ]
}

// The hub's error logs: which operation was throttled and with which code (50011 server busy, 50002 too few units).
// Part of the template so that a rebuild keeps it.
resource ehDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  scope: ehns
  name: 'diag-evhns-errors'
  properties: {
    workspaceId: law.id
    logAnalyticsDestinationType: 'Dedicated'
    logs: [
      {
        category: 'DiagnosticErrorLogs'
        enabled: true
      }
    ]
  }
}

// ---------------------------------------------------------------- Azure Data Explorer
resource adx 'Microsoft.Kusto/clusters@2023-08-15' = {
  name: names.adx
  location: location
  tags: tags
  sku: {
    name: adxSku
    tier: 'Standard'
    capacity: adxNodes
  }
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    enableStreamingIngest: true
    enableAutoStop: false
    publicNetworkAccess: 'Enabled'
    engineType: 'V3'
  }
}

resource db 'Microsoft.Kusto/clusters/databases@2023-08-15' = {
  parent: adx
  name: names.db
  location: location
  kind: 'ReadWrite'
  properties: {
    softDeletePeriod: 'P90D'
    hotCachePeriod: 'P31D'
  }
}

// The deploying account needs AllDatabasesAdmin to set the managed identity policy in setup.kql (and to query ADX).
resource adxAdmin 'Microsoft.Kusto/clusters/principalAssignments@2023-08-15' = {
  parent: adx
  name: 'presenter-admin'
  properties: {
    principalId: presenterUpn
    principalType: 'User'
    role: 'AllDatabasesAdmin'
    tenantId: tenant().tenantId
  }
}

resource dbScript 'Microsoft.Kusto/clusters/databases/scripts@2023-08-15' = {
  parent: db
  name: 'setup'
  properties: {
    #disable-next-line use-secure-value-for-secure-inputs // the script holds table definitions, not secrets
    scriptContent: replace(replace(loadTextContent('../adx/setup.kql'), '__TENANT_DOMAIN__', tenantDomain), '__DB__', names.db)
    continueOnErrors: false
  }
  dependsOn: [
    adxAdmin
  ]
}

resource raAdx 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(hub.id, adx.id, roleIds.ehDataReceiver)
  scope: hub
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleIds.ehDataReceiver)
    principalId: adx.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

resource dataConnection 'Microsoft.Kusto/clusters/databases/dataConnections@2023-08-15' = {
  parent: db
  name: 'dc-entra-logs'
  location: location
  kind: 'EventHub'
  properties: {
    eventHubResourceId: hub.id
    consumerGroup: cgAdx.name
    tableName: 'EntraRaw'
    mappingRuleName: 'EntraRawMap'
    dataFormat: 'MULTIJSON'
    eventSystemProperties: [
      'x-opt-enqueued-time'
    ]
    compression: 'None'
    managedIdentityResourceId: adx.id
    databaseRouting: 'Single'
  }
  dependsOn: [
    dbScript
    raAdx
    ehRules
  ]
}

// ---------------------------------------------------------------- presenter and generator access to the hub
resource raPresenter 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(hub.id, presenterObjectId, roleIds.ehDataReceiver)
  scope: hub
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleIds.ehDataReceiver)
    principalId: presenterObjectId
    principalType: 'User'
  }
}

resource raGen 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(hub.id, idGen.id, roleIds.ehDataSender)
  scope: hub
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleIds.ehDataSender)
    principalId: idGen.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// ---------------------------------------------------------------- Container Apps
resource env 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: names.env
  location: location
  tags: tags
  properties: {
    vnetConfiguration: {
      infrastructureSubnetId: acaSubnetId
      internal: true
    }
    workloadProfiles: [
      {
        name: 'Consumption'
        workloadProfileType: 'Consumption'
      }
    ]
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: law.properties.customerId
        sharedKey: law.listKeys().primarySharedKey
      }
    }
    zoneRedundant: false
  }
  dependsOn: [
    vnet
  ]
}

resource generator 'Microsoft.App/containerApps@2024-03-01' = {
  name: names.gen
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${idGen.id}': {}
    }
  }
  properties: {
    environmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
    }
    template: {
      containers: [
        {
          name: 'generator'
          image: image
          command: [
            'python3'
            '-c'
            bootstrap
          ]
          env: [
            {
              name: 'APP_GZ_B64'
              value: generatorCodeGz
            }
            {
              name: 'TEMPLATES_GZ_B64'
              value: templatesGz
            }
            {
              name: 'EH_NAMESPACE'
              value: '${ehns.name}.servicebus.windows.net'
            }
            {
              name: 'EH_NAME'
              value: hub.name
            }
            {
              name: 'AZURE_CLIENT_ID'
              value: idGen.properties.clientId
            }
            {
              name: 'DAILY_GB'
              value: string(generatorDailyGb)
            }
            {
              name: 'SHAPE'
              value: generatorShape
            }
            {
              name: 'REPLICAS'
              value: string(generatorReplicas)
            }
            {
              name: 'LOAD_MODE'
              value: loadMode
            }
            {
              name: 'THREADS'
              value: string(generatorThreads)
            }
            {
              name: 'MESSAGE_BYTES'
              value: string(generatorEventBytes)
            }
            {
              name: 'PROFILE'
              value: trafficProfile
            }
            {
              name: 'BURST_EVERY_MIN'
              value: string(burstEveryMin)
            }
            {
              name: 'BURST_OFFSET_MIN'
              value: string(burstOffsetMin)
            }
            {
              name: 'BURST_PAUSE_SEC'
              value: string(burstPauseSec)
            }
            {
              name: 'BURST_FACTOR'
              value: burstFactor
            }
            {
              name: 'TZ_OFFSET_HOURS'
              value: '7'
            }
          ]
          resources: {
            cpu: json(generatorCpu)
            memory: generatorMemory
          }
        }
      ]
      scale: {
        minReplicas: generatorReplicas
        maxReplicas: generatorReplicas
      }
    }
  }
  dependsOn: [
    raGen
    ehRules
  ]
}

resource canary 'Microsoft.App/jobs@2024-03-01' = if (!empty(canaryAppId)) {
  name: names.canary
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${idCanary.id}': {}
    }
  }
  properties: {
    environmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      triggerType: 'Schedule'
      replicaTimeout: 110
      replicaRetryLimit: 0
      scheduleTriggerConfig: {
        cronExpression: '* * * * *'
        parallelism: 1
        replicaCompletionCount: 1
      }
    }
    template: {
      containers: [
        {
          name: 'canary'
          image: image
          command: [
            'python3'
            '-c'
            bootstrap
          ]
          env: [
            {
              name: 'APP_GZ_B64'
              value: canaryCodeGz
            }
            {
              name: 'TENANT_ID'
              value: tenant().tenantId
            }
            {
              name: 'CANARY_APP_ID'
              value: canaryAppId
            }
            {
              name: 'MI_CLIENT_ID'
              value: idCanary.properties.clientId
            }
          ]
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
        }
      ]
    }
  }
}

// ---------------------------------------------------------------- outputs
output eventHubsNamespace string = ehns.name
output eventHubsNamespaceId string = ehns.id
output eventHubId string = hub.id
output eventHubAuthRuleId string = '${ehns.id}/authorizationRules/RootManageSharedAccessKey'
output adxName string = adx.name
output adxId string = adx.id
output adxUri string = adx.properties.uri
output adxDatabase string = db.name
output canaryIdentityPrincipalId string = idCanary.properties.principalId
output canaryIdentityClientId string = idCanary.properties.clientId
output generatorIdentityClientId string = idGen.properties.clientId
output natPublicIp string = natPip.properties.ipAddress
output appSubnetId string = appSubnetId
output logAnalyticsId string = law.id
output generatorName string = names.gen
output canaryJobName string = names.canary
