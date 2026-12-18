# Executed on the worker before target actions, then again on each target.
function Confirm-AniScope($Vars, [switch]$Target) {
    if ($Vars['Octopus.Space.Id'] -ne 'Spaces-1' -or
        $Vars['Octopus.Project.Id'] -ne 'Projects-402' -or
        $Vars['Octopus.Environment.Id'] -ne 'Environments-3') {
        throw 'Use Deploy All Projects in the Default space and Production environment.'
    }
    $tags = @(([string]$Vars['Octopus.Deployment.Tenant.Tags'] -split ',') |
        ForEach-Object { $_.Trim() } | Where-Object { $_ -like 'Operation/*' })
    if ($Vars['Octopus.Deployment.Tenant.Id'] -notmatch '^Tenants-\d+$' -or
        [string]::IsNullOrWhiteSpace($Vars['Octopus.Deployment.Tenant.Name']) -or
        $Vars['Tenant.Partner'] -ne 'talkdesk' -or $tags.Count -ne 1 -or
        $tags[0] -notin 'Operation/Production','Operation/Test','Operation/Sandbox') {
        throw 'Select a Talkdesk tenant with one Production, Test or Sandbox operation tag. Check Tenant.Partner.'
    }
    $machine = [string]$Vars['Octopus.Deployment.Machines']
    if ($machine -notmatch '^Machines-\d+$' -or ($Target -and $Vars['Octopus.Machine.Id'] -ne $machine)) {
        throw 'Expected one tenant VM. Check the aio target and tenant association.'
    }
}
