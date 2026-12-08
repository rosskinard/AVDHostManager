# Credential providers, chosen per purpose in settings (Credentials.<Purpose>.Provider):
#   Prompt            the operator types it in the confirm dialog (default)
#   KeyVault          Azure Key Vault: VaultName + PasswordSecretName, and UserName or UserSecretName
#   SecretManagement  a PowerShell SecretManagement vault: SecretVault + SecretName (a PSCredential, or
#                     a secret string/SecureString with UserName)
# BeyondTrust Password Safe is planned for a later version.
# A credential is fetched once per batch and is never written to disk or to the audit log.

$script:AhmCredentialProviders = @('Prompt', 'KeyVault', 'SecretManagement')

function Get-AhmCredentialSetting {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Purpose,
        [Parameter(Mandatory)] [hashtable] $Settings
    )
    $config = $Settings.Credentials[$Purpose]
    if (-not $config) { $config = @{ Provider = 'Prompt' } }
    if (-not $config.Provider) { $config.Provider = 'Prompt' }
    $config
}

function Get-AhmCredential {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Purpose,
        [Parameter(Mandatory)] [hashtable] $Settings,
        [pscredential] $PromptedCredential
    )
    $config = Get-AhmCredentialSetting -Purpose $Purpose -Settings $Settings
    switch ($config.Provider) {
        'Prompt' {
            if (-not $PromptedCredential) { throw 'This action needs a domain account. Enter it in the confirmation dialog.' }
            return $PromptedCredential
        }
        'KeyVault' {
            if (-not $config.VaultName -or -not $config.PasswordSecretName) { throw 'Key Vault credentials need VaultName and PasswordSecretName in settings.' }
            $user = if ($config.UserName) { [string]$config.UserName }
            elseif ($config.UserSecretName) { Get-AzKeyVaultSecret -VaultName $config.VaultName -Name $config.UserSecretName -AsPlainText -ErrorAction Stop }
            else { throw 'Key Vault credentials need UserName or UserSecretName in settings.' }
            $secret = Get-AzKeyVaultSecret -VaultName $config.VaultName -Name $config.PasswordSecretName -ErrorAction Stop
            return [pscredential]::new($user, $secret.SecretValue)
        }
        'SecretManagement' {
            if (-not $config.SecretName) { throw 'SecretManagement credentials need SecretName in settings.' }
            Import-Module Microsoft.PowerShell.SecretManagement -ErrorAction Stop
            $params = @{ Name = $config.SecretName; ErrorAction = 'Stop' }
            if ($config.SecretVault) { $params.Vault = $config.SecretVault }
            $secret = Get-Secret @params
            if ($secret -is [pscredential]) { return $secret }
            if (-not $config.UserName) { throw "Secret '$($config.SecretName)' is not a credential, so settings need UserName." }
            $secure = if ($secret -is [securestring]) { $secret } else { ConvertTo-SecureString -String ([string]$secret) -AsPlainText -Force }
            return [pscredential]::new([string]$config.UserName, $secure)
        }
        default { throw "The credential provider '$($config.Provider)' is not supported yet. Use one of: $($script:AhmCredentialProviders -join ', ')." }
    }
}
