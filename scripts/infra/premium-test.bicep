// Premium test hubs next to the Standard hub of main.bicep, read by the same ADX cluster into their own database.
// Side-by-side test (nameTag prem): Premium next to the Standard hub at the reference day's volume (65-premium-test.ps1).
// Growth test (27-28 Nov 2026, nameTag grow, 100 partitions): stepped rates up to 108 MB/s (66-growth-test.ps1).
// Deleted after each test. Deploy in two steps: deployAdx=false (namespace only), then deployAdx=true.
targetScope = 'resourceGroup'

param location string = 'indonesiacentral'
param prefix string = 'esd'
param tags object = {}

@description('Premium processing units (1, 2, 4, 6, 8, 10, 12 or 16).')
@allowed([
  1
  2
  4
  6
  8
  10
  12
  16
])
param processingUnits int = 4

@description('Also create the ADX database, its tables (setup.kql) and the data connection. Needs the cluster to be idle.')
param deployAdx bool = false

@description('Entra tenant domain of the demo users (used by setup.kql).')
param tenantDomain string

@description('Middle part of the namespace name: prem = test D (side by side), grow = the stepped growth test.')
param nameTag string = 'prem'

@description('Partitions of the hub (Premium allows up to 100 per event hub and can add more later, never fewer).')
@minValue(1)
@maxValue(100)
param partitionCount int = 32

@description('How long the hub keeps events, in hours.')
param retentionHours int = 168

@description('ADX database that reads this hub.')
param databaseName string = 'entra_siem_premium'

@description('Name of the ADX data connection.')
param dataConnectionName string = 'dc-entra-logs-premium'

var suffix = take(uniqueString(resourceGroup().id), 5)
var names = {
  ehns: 'evhns-${prefix}-${nameTag}-${suffix}'
  hub: 'entra-logs'
  adx: 'adx${prefix}${suffix}'
  db: databaseName
  idGen: 'id-${prefix}-generator'
  vnet: 'vnet-${prefix}-core'
  law: 'log-${prefix}-core'
}
var roleIds = {
  ehDataReceiver: 'a638d3c7-ab3a-418d-83e6-5f17a39d4fde'
  ehDataSender: '2b629674-e913-4c01-ae53-ef4638d8f975'
}
var acaSubnetId = resourceId('Microsoft.Network/virtualNetworks/subnets', names.vnet, 'snet-aca')

resource adx 'Microsoft.Kusto/clusters@2023-08-15' existing = {
  name: names.adx
}

resource idGen 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: names.idGen
}

resource law 'Microsoft.OperationalInsights/workspaces@2023-09-01' existing = {
  name: names.law
}

// ---------------------------------------------------------------- Event Hubs Premium (same settings as the Standard hub)
resource ehns 'Microsoft.EventHub/namespaces@2024-01-01' = {
  name: names.ehns
  location: location
  tags: tags
  sku: {
    name: 'Premium'
    tier: 'Premium'
    capacity: processingUnits
  }
  properties: {
    disableLocalAuth: true
    minimumTlsVersion: '1.2'
    publicNetworkAccess: 'Enabled'
    zoneRedundant: true
  }
}

resource hub 'Microsoft.EventHub/namespaces/eventhubs@2024-01-01' = {
  parent: ehns
  name: names.hub
  properties: {
    partitionCount: partitionCount
    retentionDescription: {
      cleanupPolicy: 'Delete'
      retentionTimeInHours: retentionHours
    }
  }
}

resource cgAdx 'Microsoft.EventHub/namespaces/eventhubs/consumergroups@2024-01-01' = {
  parent: hub
  name: 'adx'
  properties: {
    userMetadata: 'Azure Data Explorer (Premium test)'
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
    ]
    ipRules: []
  }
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

resource raGen 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(hub.id, idGen.id, roleIds.ehDataSender)
  scope: hub
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleIds.ehDataSender)
    principalId: idGen.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// The hub's error logs (which operation was throttled), in the same workspace and table as the Standard hub's.
resource diag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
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

// ---------------------------------------------------------------- ADX: own database, same tables and policies
resource db 'Microsoft.Kusto/clusters/databases@2023-08-15' = if (deployAdx) {
  parent: adx
  name: names.db
  location: location
  kind: 'ReadWrite'
  properties: {
    softDeletePeriod: 'P30D'
    hotCachePeriod: 'P31D'
  }
}

resource dbScript 'Microsoft.Kusto/clusters/databases/scripts@2023-08-15' = if (deployAdx) {
  parent: db
  name: 'setup'
  properties: {
    #disable-next-line use-secure-value-for-secure-inputs // the script holds table definitions, not secrets
    scriptContent: replace(replace(loadTextContent('../adx/setup.kql'), '__TENANT_DOMAIN__', tenantDomain), '__DB__', names.db)
    continueOnErrors: false
  }
}

resource dataConnection 'Microsoft.Kusto/clusters/databases/dataConnections@2023-08-15' = if (deployAdx) {
  parent: db
  name: dataConnectionName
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

output namespaceName string = ehns.name
output namespaceId string = ehns.id
output eventHubId string = hub.id
output database string = names.db
