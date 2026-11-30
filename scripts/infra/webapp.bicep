// Entra-to-SIEM streaming demo - Demo Control Center web app (docs/SETUP.md).
// Azure App Service (Linux, Python 3.12) in Indonesia Central with Microsoft Entra sign-in for the presenter only.
// No secrets: sign-in uses a federated credential from a user-assigned managed identity, and the app reaches
// Azure Resource Manager, Azure Data Explorer, Azure Monitor and Event Hubs with a second managed identity.
// Deploy after main.bicep (it needs the core outputs) with ops\80-deploy-webapp.ps1.
targetScope = 'resourceGroup'

@description('Region of the web app (same as the core).')
param location string = 'indonesiacentral'

@description('Short prefix used in resource names.')
param prefix string = 'esd'

@description('Tags applied to every resource.')
param tags object = {}

@description('Application (client) ID of the sign-in app registration (esd-demo-control).')
param signInClientId string

@description('Object ID of the presenter; the only identity allowed to sign in.')
param presenterObjectId string

@description('Entra tenant domain of the demo users.')
param tenantDomain string

@description('Event Hubs namespace from main.bicep.')
param ehNamespaceName string

@description('ADX cluster name from main.bicep.')
param adxName string

@description('ADX database name from main.bicep.')
param adxDatabaseName string

@description('Generator Container App name from main.bicep.')
param generatorName string

@description('Canary Container Apps job name from main.bicep.')
param canaryJobName string

@description('Resource ID of the subnet snet-app (main.bicep output appSubnetId).')
param appSubnetId string

@description('Resource ID of the Log Analytics workspace (main.bicep output logAnalyticsId).')
param logAnalyticsId string

@description('App Service plan size. B1 is enough for one presenter.')
param skuName string = 'B1'

var suffix = take(uniqueString(resourceGroup().id), 5)
var names = {
  plan: 'asp-${prefix}-control'
  site: 'app-${prefix}-control-${suffix}'
  idOps: 'id-${prefix}-control'
  idSignIn: 'id-${prefix}-control-signin'
}
var roleIds = {
  ehDataReceiver: 'a638d3c7-ab3a-418d-83e6-5f17a39d4fde'
}

resource ehns 'Microsoft.EventHub/namespaces@2024-01-01' existing = {
  name: ehNamespaceName
}

resource hub 'Microsoft.EventHub/namespaces/eventhubs@2024-01-01' existing = {
  parent: ehns
  name: 'entra-logs'
}

resource adx 'Microsoft.Kusto/clusters@2023-08-15' existing = {
  name: adxName
}

resource db 'Microsoft.Kusto/clusters/databases@2023-08-15' existing = {
  parent: adx
  name: adxDatabaseName
}

// ---------------------------------------------------------------- identities
// id-esd-control: what the app does (change the load, read ADX, metrics and the hub).
resource idOps 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: names.idOps
  location: location
  tags: tags
}

// id-esd-control-signin: used only as the sign-in credential of the app registration (no client secret).
resource idSignIn 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: names.idSignIn
  location: location
  tags: tags
}

// ---------------------------------------------------------------- least-privilege role for the operations
resource operatorRole 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(resourceGroup().id, 'esd-demo-operator')
  properties: {
    roleName: 'Entra SIEM demo operator (${resourceGroup().name})'
    description: 'Demo Control Center: change the synthetic load (generator, ADX nodes and state, Event Hubs throughput units) and read status and metrics. Cannot delete anything.'
    type: 'CustomRole'
    assignableScopes: [
      resourceGroup().id
    ]
    permissions: [
      {
        actions: [
          'Microsoft.Resources/subscriptions/resourceGroups/read'
          'Microsoft.App/containerApps/read'
          'Microsoft.App/containerApps/write'
          'Microsoft.App/containerApps/revisions/read'
          'Microsoft.App/jobs/read'
          'Microsoft.App/jobs/executions/read'
          'Microsoft.App/managedEnvironments/read'
          'Microsoft.App/managedEnvironments/join/action'
          'Microsoft.App/locations/*/read'
          'Microsoft.ManagedIdentity/userAssignedIdentities/assign/action'
          'Microsoft.Kusto/clusters/read'
          'Microsoft.Kusto/clusters/write'
          'Microsoft.Kusto/clusters/start/action'
          'Microsoft.Kusto/clusters/stop/action'
          'Microsoft.Kusto/locations/operationResults/read'
          'Microsoft.EventHub/namespaces/read'
          'Microsoft.EventHub/namespaces/write'
          'Microsoft.EventHub/namespaces/eventhubs/read'
          'Microsoft.EventHub/namespaces/eventhubs/consumergroups/read'
          'Microsoft.Insights/metrics/read'
          'Microsoft.Insights/metricDefinitions/read'
        ]
        notActions: []
        dataActions: []
        notDataActions: []
      }
    ]
  }
}

resource raOperator 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(resourceGroup().id, idOps.id, 'esd-demo-operator')
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', operatorRole.name)
    principalId: idOps.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// Read events for the "Inside the hub" page (consumer group viewer).
resource raHub 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(hub.id, idOps.id, roleIds.ehDataReceiver)
  scope: hub
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleIds.ehDataReceiver)
    principalId: idOps.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// Query the demo database. ADX identifies applications by their application (client) ID.
resource adxViewer 'Microsoft.Kusto/clusters/databases/principalAssignments@2023-08-15' = {
  parent: db
  name: 'demo-control-center'
  properties: {
    principalId: idOps.properties.clientId
    principalType: 'App'
    role: 'Viewer'
    tenantId: tenant().tenantId
  }
}

// ---------------------------------------------------------------- App Service
resource plan 'Microsoft.Web/serverfarms@2024-04-01' = {
  name: names.plan
  location: location
  tags: tags
  kind: 'linux'
  sku: {
    name: skuName
  }
  properties: {
    reserved: true
  }
}

resource site 'Microsoft.Web/sites@2024-04-01' = {
  name: names.site
  location: location
  tags: tags
  kind: 'app,linux'
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${idOps.id}': {}
      '${idSignIn.id}': {}
    }
  }
  properties: {
    serverFarmId: plan.id
    httpsOnly: true
    clientAffinityEnabled: false
    virtualNetworkSubnetId: appSubnetId
    vnetRouteAllEnabled: true
    siteConfig: {
      linuxFxVersion: 'PYTHON|3.12'
      appCommandLine: 'gunicorn --bind=0.0.0.0:8000 --workers 1 --threads 8 --timeout 120 app:app'
      alwaysOn: true
      ftpsState: 'Disabled'
      minTlsVersion: '1.2'
      scmMinTlsVersion: '1.2'
      http20Enabled: true
      healthCheckPath: '/healthz'
      appSettings: [
        {
          name: 'SCM_DO_BUILD_DURING_DEPLOYMENT'
          value: 'true'
        }
        {
          name: 'AZURE_CLIENT_ID'
          value: idOps.properties.clientId
        }
        {
          name: 'OVERRIDE_USE_MI_FIC_ASSERTION_CLIENTID'
          value: idSignIn.properties.clientId
        }
        {
          name: 'DEMO_SUBSCRIPTION_ID'
          value: subscription().subscriptionId
        }
        {
          name: 'DEMO_RESOURCE_GROUP'
          value: resourceGroup().name
        }
        {
          name: 'DEMO_EH_NAMESPACE'
          value: ehns.name
        }
        {
          name: 'DEMO_EH_NAME'
          value: hub.name
        }
        {
          name: 'DEMO_EH_CONSUMER_GROUP'
          value: 'viewer'
        }
        {
          name: 'DEMO_ADX_NAME'
          value: adx.name
        }
        {
          name: 'DEMO_ADX_URI'
          value: adx.properties.uri
        }
        {
          name: 'DEMO_ADX_DATABASE'
          value: adxDatabaseName
        }
        {
          name: 'DEMO_GENERATOR_APP'
          value: generatorName
        }
        {
          name: 'DEMO_CANARY_JOB'
          value: canaryJobName
        }
        {
          name: 'DEMO_TENANT_DOMAIN'
          value: tenantDomain
        }
        {
          name: 'DEMO_DATA_DIR'
          value: '/home/data'
        }
      ]
    }
  }
}

// Microsoft Entra sign-in. Only the presenter's object ID is accepted (and the enterprise app requires assignment).
resource auth 'Microsoft.Web/sites/config@2024-04-01' = {
  parent: site
  name: 'authsettingsV2'
  properties: {
    platform: {
      enabled: true
    }
    globalValidation: {
      requireAuthentication: true
      unauthenticatedClientAction: 'RedirectToLoginPage'
      redirectToProvider: 'azureactivedirectory'
      excludedPaths: [
        '/healthz'
      ]
    }
    identityProviders: {
      azureActiveDirectory: {
        enabled: true
        registration: {
          clientId: signInClientId
          clientSecretSettingName: 'OVERRIDE_USE_MI_FIC_ASSERTION_CLIENTID'
          openIdIssuer: '${environment().authentication.loginEndpoint}${tenant().tenantId}/v2.0'
        }
        validation: {
          allowedAudiences: [
            'api://${signInClientId}'
          ]
          defaultAuthorizationPolicy: {
            allowedPrincipals: {
              identities: [
                presenterObjectId
              ]
            }
          }
        }
      }
    }
    login: {
      tokenStore: {
        enabled: true
      }
    }
    httpSettings: {
      requireHttps: true
    }
  }
}

// No FTP or basic-auth deployments; code is deployed with az webapp deploy (Microsoft Entra authentication).
resource ftpOff 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2024-04-01' = {
  parent: site
  name: 'ftp'
  properties: {
    allow: false
  }
}

resource scmOff 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2024-04-01' = {
  parent: site
  name: 'scm'
  properties: {
    allow: false
  }
}

resource siteDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'to-log-analytics'
  scope: site
  properties: {
    workspaceId: logAnalyticsId
    logs: [
      {
        categoryGroup: 'allLogs'
        enabled: true
      }
    ]
  }
}

output siteName string = site.name
output hostName string = site.properties.defaultHostName
output signInIdentityPrincipalId string = idSignIn.properties.principalId
output operationsIdentityClientId string = idOps.properties.clientId
output operatorRoleName string = operatorRole.properties.roleName
