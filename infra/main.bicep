// Vaultwarden on Azure Container Apps: SQLite + Litestream, scale to zero.
// Architecture and runbook: see README.md.

targetScope = 'resourceGroup'

@description('Azure region.')
param location string = resourceGroup().location

@description('Short prefix for resource names (lowercase letters and digits).')
@maxLength(6)
param prefix string = 'vw'

@description('Container image pinned by digest: ghcr.io/<owner>/vaultwarden-litestream@sha256:...')
param image string

@description('Create the container app and the backup job. False on the first run, until the RSA key is in Key Vault.')
param deployApp bool = false

@description('Public URL of the vault, e.g. https://vault.example.com. Empty = the Container Apps default URL.')
param domain string = ''

@description('Header Vaultwarden reads the client IP from (CF-Connecting-IP behind Cloudflare).')
param ipHeader string = 'X-Forwarded-For'

@description('CIDR ranges allowed to reach the ingress. Empty = everyone.')
param allowedIpRanges array = []

@description('Private access: no public ingress, Vaultwarden is published only inside a Tailscale tailnet (always on).')
param privateAccess bool = false

@description('Tailscale machine name of the vault (https://<name>.<tailnet>.ts.net).')
param tailscaleHostname string = 'vault'

@description('0 = scale to zero when idle (free tier), 1 = always on. Ignored with privateAccess.')
@allowed([0, 1])
param minReplicas int = 0

@description('Only for the very first start: allow starting with an empty database.')
param allowEmptyStart bool = false

@description('Allow new accounts to sign up (only while creating your own account).')
param signupsAllowed bool = false

@description('Object id of the administrator: manages Key Vault secrets and can read the backups.')
param adminPrincipalId string

@description('GitHub repository (owner/name) allowed to roll out new images via OIDC. Empty = no CI deploys.')
param githubRepo string = ''

@description('Monthly budget alert in the billing currency.')
param budgetAmount int = 5

@description('Email addresses for the budget alert. Empty = no budget.')
param budgetEmails array = []

@description('First day of the budget period (must be the first day of a month).')
param budgetStartDate string = '${utcNow('yyyy-MM')}-01'

var suffix = uniqueString(resourceGroup().id)
var names = {
  law: 'log-${prefix}-${suffix}'
  kv: 'kv-${prefix}-${suffix}'
  stDb: 'st${prefix}db${suffix}'
  stFiles: 'st${prefix}fs${suffix}'
  env: 'cae-${prefix}'
  app: 'ca-${prefix}'
  job: 'caj-${prefix}-backup'
  idApp: 'id-${prefix}-app'
  idBackup: 'id-${prefix}-backup'
  idDeploy: 'id-${prefix}-deploy'
}
var roles = {
  kvSecretsUser: '4633458b-17de-408a-b874-0445c86b69e6'
  kvSecretsOfficer: 'b86a8fe4-44ce-4948-aee5-eccb2c155cd7'
  blobReader: '2a2b9908-6ea1-4ae2-8e65-a410df84e7d1'
  blobContributor: 'ba92f5b4-2d11-453d-a403-e96b0029c9fe'
  contributor: 'b24988ac-6180-42a0-ab88-20f7382dd24c'
  reader: 'acdd72a7-3385-48ef-bd42-f606fba81ae7'
  miOperator: 'f1a07417-d97a-45cb-824c-7a7467783830'
}

// ---------------------------------------------------------------- monitoring

resource law 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: names.law
  location: location
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
    // ~3 GB/month at most: stays inside the 5 GB/month free allowance.
    workspaceCapping: { dailyQuotaGb: json('0.1') }
  }
}

// ---------------------------------------------------------------- identities

resource idApp 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: names.idApp
  location: location
}

resource idBackup 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: names.idBackup
  location: location
}

resource idDeploy 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = if (!empty(githubRepo)) {
  name: names.idDeploy
  location: location
}

// GitHub Actions on the main branch can log in as idDeploy (no secrets stored on GitHub).
resource idDeployGithub 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2023-01-31' = if (!empty(githubRepo)) {
  parent: idDeploy
  name: 'github-main'
  properties: {
    issuer: 'https://token.actions.githubusercontent.com'
    subject: 'repo:${githubRepo}:ref:refs/heads/main'
    audiences: ['api://AzureADTokenExchange']
  }
}

// Custom role: read, list and create blobs, but never delete blobs or versions.
resource roleBlobWriter 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(subscription().id, resourceGroup().id, 'blob-writer-no-delete')
  properties: {
    roleName: 'Blob writer without delete (${resourceGroup().name})'
    description: 'Read, list and create blobs. Cannot delete blobs or blob versions.'
    type: 'CustomRole'
    permissions: [
      {
        actions: []
        notActions: []
        dataActions: [
          'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/read'
          'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/write'
          'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/add/action'
        ]
        notDataActions: []
      }
    ]
    assignableScopes: [resourceGroup().id]
  }
}

// ---------------------------------------------------------------- storage: database replica + snapshots (no keys)

resource stDb 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: names.stDb
  location: location
  sku: { name: 'Standard_ZRS' }
  kind: 'StorageV2'
  properties: {
    accessTier: 'Hot'
    allowSharedKeyAccess: false // Entra ID only: no account keys exist in practice
    defaultToOAuthAuthentication: true
    allowBlobPublicAccess: false
    allowCrossTenantReplication: false
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    publicNetworkAccess: 'Enabled' // Container Apps without a VNet has no fixed egress IPs
    networkAcls: { defaultAction: 'Allow', bypass: 'AzureServices' }
    encryption: {
      keySource: 'Microsoft.Storage'
      requireInfrastructureEncryption: true
      services: {
        blob: { enabled: true, keyType: 'Account' }
        file: { enabled: true, keyType: 'Account' }
      }
    }
  }
}

resource stDbBlob 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = {
  parent: stDb
  name: 'default'
  properties: {
    isVersioningEnabled: true
    deleteRetentionPolicy: { enabled: true, days: 30 }
    containerDeleteRetentionPolicy: { enabled: true, days: 30 }
  }
}

resource cLitestream 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  parent: stDbBlob
  name: 'litestream'
  properties: { publicAccess: 'None' }
}

resource cSnapshots 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  parent: stDbBlob
  name: 'snapshots'
  properties: { publicAccess: 'None' }
}

// Holds the lock blob leased by the running instance (single writer).
resource cLocks 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  parent: stDbBlob
  name: 'locks'
  properties: { publicAccess: 'None' }
}

resource stDbLifecycle 'Microsoft.Storage/storageAccounts/managementPolicies@2023-05-01' = {
  parent: stDb
  name: 'default'
  dependsOn: [stDbBlob]
  properties: {
    policy: {
      rules: [
        {
          name: 'snapshots-expire'
          enabled: true
          type: 'Lifecycle'
          definition: {
            filters: { blobTypes: ['blockBlob'], prefixMatch: ['snapshots/'] }
            actions: {
              baseBlob: {
                tierToCool: { daysAfterModificationGreaterThan: 30 }
                delete: { daysAfterModificationGreaterThan: 365 }
              }
            }
          }
        }
        {
          // Deleted or overwritten blobs stay available as previous versions for 30 days.
          name: 'old-versions-expire'
          enabled: true
          type: 'Lifecycle'
          definition: {
            filters: { blobTypes: ['blockBlob'] }
            actions: { version: { delete: { daysAfterCreationGreaterThan: 30 } } }
          }
        }
      ]
    }
  }
}

// Log every delete on the database storage account.
resource stDbBlobDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'audit-deletes'
  scope: stDbBlob
  properties: {
    workspaceId: law.id
    logs: [{ category: 'StorageDelete', enabled: true }]
  }
}

// ---------------------------------------------------------------- storage: attachments and Sends (Azure Files)

resource stFiles 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: names.stFiles
  location: location
  sku: { name: 'Standard_ZRS' }
  kind: 'StorageV2'
  properties: {
    allowSharedKeyAccess: true // required by the SMB mount of Container Apps
    allowBlobPublicAccess: false
    allowCrossTenantReplication: false
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    publicNetworkAccess: 'Enabled'
    networkAcls: { defaultAction: 'Allow', bypass: 'AzureServices' }
  }
}

resource stFilesSvc 'Microsoft.Storage/storageAccounts/fileServices@2023-05-01' = {
  parent: stFiles
  name: 'default'
  properties: {
    shareDeleteRetentionPolicy: { enabled: true, days: 30 }
  }
}

resource share 'Microsoft.Storage/storageAccounts/fileServices/shares@2023-05-01' = {
  parent: stFilesSvc
  name: 'vaultwarden'
  properties: {
    accessTier: 'TransactionOptimized'
    enabledProtocols: 'SMB'
    shareQuota: 5
  }
}

// Tailscale node state (keys, HTTPS certificate). Not part of the backups.
resource shareTailscale 'Microsoft.Storage/storageAccounts/fileServices/shares@2023-05-01' = {
  parent: stFilesSvc
  name: 'tailscale'
  properties: {
    accessTier: 'TransactionOptimized'
    enabledProtocols: 'SMB'
    shareQuota: 1
  }
}

// ---------------------------------------------------------------- key vault

resource kv 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: names.kv
  location: location
  properties: {
    tenantId: subscription().tenantId
    sku: { family: 'A', name: 'standard' }
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: 90
    enablePurgeProtection: true
    publicNetworkAccess: 'Enabled'
    networkAcls: { defaultAction: 'Allow', bypass: 'AzureServices' }
  }
}

resource kvDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'audit'
  scope: kv
  properties: {
    workspaceId: law.id
    logs: [{ category: 'AuditEvent', enabled: true }]
  }
}

// ---------------------------------------------------------------- role assignments

resource raAppKv 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(kv.id, idApp.id, roles.kvSecretsUser)
  scope: kv
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.kvSecretsUser)
    principalId: idApp.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource raAdminKv 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(kv.id, adminPrincipalId, roles.kvSecretsOfficer)
  scope: kv
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.kvSecretsOfficer)
    principalId: adminPrincipalId
    principalType: 'User'
  }
}

// Litestream removes its old files itself: delete is allowed in this container only.
// Blob Data Contributor cannot delete previous versions, so deleted files stay
// recoverable for 30 days.
resource raAppReplica 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(cLitestream.id, idApp.id, roles.blobContributor)
  scope: cLitestream
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.blobContributor)
    principalId: idApp.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource raAppLocks 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(cLocks.id, idApp.id, roleBlobWriter.id)
  scope: cLocks
  properties: {
    roleDefinitionId: roleBlobWriter.id
    principalId: idApp.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource raBackupReplica 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(cLitestream.id, idBackup.id, roles.blobReader)
  scope: cLitestream
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.blobReader)
    principalId: idBackup.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource raBackupSnapshots 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(cSnapshots.id, idBackup.id, roleBlobWriter.id)
  scope: cSnapshots
  properties: {
    roleDefinitionId: roleBlobWriter.id
    principalId: idBackup.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource raAdminBackups 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(stDb.id, adminPrincipalId, roles.blobReader)
  scope: stDb
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.blobReader)
    principalId: adminPrincipalId
    principalType: 'User'
  }
}

// ---------------------------------------------------------------- container apps environment

resource env 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: names.env
  location: location
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: law.properties.customerId
        sharedKey: law.listKeys().primarySharedKey
      }
    }
    workloadProfiles: [{ name: 'Consumption', workloadProfileType: 'Consumption' }]
    zoneRedundant: false
  }
}

resource envFiles 'Microsoft.App/managedEnvironments/storages@2024-03-01' = {
  parent: env
  name: 'vwfiles'
  properties: {
    azureFile: {
      accountName: stFiles.name
      accountKey: stFiles.listKeys().keys[0].value
      shareName: share.name
      accessMode: 'ReadWrite'
    }
  }
}

resource envFilesRo 'Microsoft.App/managedEnvironments/storages@2024-03-01' = {
  parent: env
  name: 'vwfilesro'
  properties: {
    azureFile: {
      accountName: stFiles.name
      accountKey: stFiles.listKeys().keys[0].value
      shareName: share.name
      accessMode: 'ReadOnly'
    }
  }
}

resource envTailscale 'Microsoft.App/managedEnvironments/storages@2024-03-01' = {
  parent: env
  name: 'vwtailscale'
  properties: {
    azureFile: {
      accountName: stFiles.name
      accountKey: stFiles.listKeys().keys[0].value
      shareName: shareTailscale.name
      accessMode: 'ReadWrite'
    }
  }
}

var ipRules = [
  for (cidr, i) in allowedIpRanges: {
    name: 'allow-${i}'
    action: 'Allow'
    ipAddressRange: cidr
  }
]

var publicUrl = empty(domain) ? 'https://${names.app}.${env.properties.defaultDomain}' : domain

var litestreamEnv = [
  { name: 'LITESTREAM_AZURE_ACCOUNT_NAME', value: stDb.name }
  { name: 'LITESTREAM_AZURE_CONTAINER', value: cLitestream.name }
]

// ---------------------------------------------------------------- vaultwarden

resource app 'Microsoft.App/containerApps@2024-03-01' = if (deployApp) {
  name: names.app
  location: location
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: { '${idApp.id}': {} }
  }
  dependsOn: [raAppKv, raAppReplica, raAppLocks]
  properties: {
    environmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: privateAccess ? null : {
        external: true
        targetPort: 8080
        transport: 'auto'
        allowInsecure: false
        traffic: [{ latestRevision: true, weight: 100 }]
        ipSecurityRestrictions: ipRules
      }
      secrets: [
        {
          name: 'rsa-key'
          keyVaultUrl: '${kv.properties.vaultUri}secrets/rsa-key'
          identity: idApp.id
        }
      ]
    }
    template: {
      terminationGracePeriodSeconds: 60
      containers: [
        {
          name: 'vaultwarden'
          image: image
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          env: concat(litestreamEnv, [
            { name: 'AZURE_CLIENT_ID', value: idApp.properties.clientId }
            { name: 'LOCK_URL', value: '${stDb.properties.primaryEndpoints.blob}${cLocks.name}/vaultwarden.lock' }
            { name: 'ALLOW_EMPTY_START', value: allowEmptyStart ? 'true' : 'false' }
            { name: 'DOMAIN', value: publicUrl }
            { name: 'IP_HEADER', value: ipHeader }
            { name: 'SIGNUPS_ALLOWED', value: signupsAllowed ? 'true' : 'false' }
            { name: 'PASSWORD_HINTS_ALLOWED', value: 'false' }
            { name: 'SHOW_PASSWORD_HINT', value: 'false' }
            { name: 'ATTACHMENTS_FOLDER', value: '/files/attachments' }
            { name: 'SENDS_FOLDER', value: '/files/sends' }
            { name: 'LOG_LEVEL', value: 'warn' }
            { name: 'ORG_EVENTS_ENABLED', value: 'true' }
            { name: 'EVENTS_DAYS_RETAIN', value: '365' }
            { name: 'TS_ENABLED', value: privateAccess ? 'true' : 'false' }
            { name: 'TS_HOSTNAME', value: tailscaleHostname }
            { name: 'TS_STATE_DIR', value: '/tsstate' }
          ])
          volumeMounts: [
            { volumeName: 'data', mountPath: '/data' }
            { volumeName: 'secrets', mountPath: '/secrets' }
            { volumeName: 'files', mountPath: '/files' }
            { volumeName: 'tsstate', mountPath: '/tsstate' }
          ]
          probes: [
            {
              type: 'Startup'
              httpGet: { path: '/alive', port: 8080 }
              initialDelaySeconds: 5
              periodSeconds: 10
              failureThreshold: 10
              timeoutSeconds: 5
            }
            {
              type: 'Liveness'
              httpGet: { path: '/alive', port: 8080 }
              periodSeconds: 30
              failureThreshold: 3
              timeoutSeconds: 5
            }
            {
              type: 'Readiness'
              httpGet: { path: '/alive', port: 8080 }
              periodSeconds: 10
              failureThreshold: 3
              timeoutSeconds: 5
            }
          ]
        }
      ]
      // Never more than one replica: SQLite + Litestream allow a single writer.
      // Private access: traffic arrives through Tailscale, not through the
      // Container Apps ingress, so the app cannot be woken up and stays on.
      scale: {
        minReplicas: privateAccess ? 1 : minReplicas
        maxReplicas: 1
        rules: privateAccess ? [] : [{ name: 'http', http: { metadata: { concurrentRequests: '50' } } }]
      }
      volumes: [
        { name: 'data', storageType: 'EmptyDir' }
        {
          name: 'secrets'
          storageType: 'Secret'
          secrets: [{ secretRef: 'rsa-key', path: 'rsa_key.pem' }]
        }
        {
          name: 'files'
          storageType: 'AzureFile'
          storageName: envFiles.name
          mountOptions: 'uid=10001,gid=10001,dir_mode=0700,file_mode=0600'
        }
        {
          name: 'tsstate'
          storageType: 'AzureFile'
          storageName: envTailscale.name
          mountOptions: 'uid=10001,gid=10001,dir_mode=0700,file_mode=0600'
        }
      ]
    }
  }
}

// ---------------------------------------------------------------- nightly backup job

resource job 'Microsoft.App/jobs@2024-03-01' = if (deployApp) {
  name: names.job
  location: location
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: { '${idBackup.id}': {} }
  }
  dependsOn: [raBackupReplica, raBackupSnapshots]
  properties: {
    environmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      triggerType: 'Schedule'
      replicaTimeout: 900
      replicaRetryLimit: 2
      scheduleTriggerConfig: {
        cronExpression: '17 2 * * *' // every night at 02:17 UTC
        parallelism: 1
        replicaCompletionCount: 1
      }
    }
    template: {
      containers: [
        {
          name: 'backup'
          image: image
          command: ['/usr/local/bin/backup.sh']
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          env: concat(litestreamEnv, [
            { name: 'AZURE_CLIENT_ID', value: idBackup.properties.clientId }
            { name: 'SNAPSHOT_URL', value: '${stDb.properties.primaryEndpoints.blob}${cSnapshots.name}' }
          ])
          volumeMounts: [{ volumeName: 'files', mountPath: '/files' }]
        }
      ]
      volumes: [
        { name: 'files', storageType: 'AzureFile', storageName: envFilesRo.name }
      ]
    }
  }
}

// ---------------------------------------------------------------- CI deploy permissions

resource raDeployRg 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(githubRepo)) {
  name: guid(resourceGroup().id, names.idDeploy, roles.reader)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.reader)
    principalId: idDeploy!.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource raDeployApp 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(githubRepo) && deployApp) {
  name: guid(resourceGroup().id, names.app, names.idDeploy, roles.contributor)
  scope: app
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.contributor)
    principalId: idDeploy!.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource raDeployJob 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(githubRepo) && deployApp) {
  name: guid(resourceGroup().id, names.job, names.idDeploy, roles.contributor)
  scope: job
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.contributor)
    principalId: idDeploy!.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// Updating an app that uses a user-assigned identity requires permission to assign it.
resource raDeployIdApp 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(githubRepo)) {
  name: guid(idApp.id, names.idDeploy, roles.miOperator)
  scope: idApp
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.miOperator)
    principalId: idDeploy!.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource raDeployIdBackup 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(githubRepo)) {
  name: guid(idBackup.id, names.idDeploy, roles.miOperator)
  scope: idBackup
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.miOperator)
    principalId: idDeploy!.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// ---------------------------------------------------------------- budget alert

resource budget 'Microsoft.Consumption/budgets@2023-11-01' = if (!empty(budgetEmails) && budgetAmount > 0) {
  name: 'budget-${prefix}'
  properties: {
    category: 'Cost'
    amount: budgetAmount
    timeGrain: 'Monthly'
    timePeriod: { startDate: budgetStartDate }
    notifications: {
      actual80: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 80
        thresholdType: 'Actual'
        contactEmails: budgetEmails
      }
      forecast100: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 100
        thresholdType: 'Forecasted'
        contactEmails: budgetEmails
      }
    }
  }
}

// ---------------------------------------------------------------- outputs

output appName string = names.app
output jobName string = names.job
output keyVaultName string = kv.name
output dbStorageName string = stDb.name
output publicUrl string = publicUrl
output appFqdn string = deployApp ? (app!.properties.configuration.?ingress.?fqdn ?? '') : ''
output domainVerificationId string = env.properties.customDomainConfiguration.customDomainVerificationId
output deployClientId string = empty(githubRepo) ? '' : idDeploy!.properties.clientId
