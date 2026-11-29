#Requires -Version 5.1
<#
.SYNOPSIS
  Publish this GKI build project to a new GitHub repo and trigger Actions.

.DESCRIPTION
  Steps: verify token -> create/get repo -> PUT each file -> dispatch workflow.

.EXAMPLE
  .\scripts\publish_to_github.ps1 -Token <PAT> -RepoName gki-findx9-plj110 -RunWorkflow
#>
param(
    [Parameter(Mandatory = $true)][string]$Token,
    [string]$RepoName = 'gki-findx9-plj110',
    [switch]$Private,
    [switch]$RunWorkflow,
    [ValidateSet('make', 'kleaf')][string]$Engine = 'make',
    [string]$KernelCommit = '82efd98459a2',
    [string]$BuildNumber = '14457512',
    [switch]$PackBoot,
    [string]$BootImgUrl = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$api = 'https://api.github.com'
$headers = @{
    'Authorization'          = 'Bearer ' + $Token
    'User-Agent'             = 'codearts-gki-publisher'
    'Accept'                 = 'application/vnd.github+json'
    'X-GitHub-Api-Version'   = '2022-11-28'
}

function Invoke-Api {
    param([string]$Method, [string]$Uri, [object]$Payload)

    $p = @{
        Method      = $Method
        Uri         = $Uri
        Headers     = $headers
        ErrorAction = 'Stop'
    }
    if ($null -ne $Payload) {
        $json = $Payload | ConvertTo-Json -Depth 8 -Compress
        $p['Body']        = [Text.Encoding]::UTF8.GetBytes($json)
        $p['ContentType'] = 'application/json; charset=utf-8'
    }
    return Invoke-RestMethod @p
}

Write-Host '== step 1: verify token ==' -ForegroundColor Cyan
$me = Invoke-Api -Method 'Get' -Uri ($api + '/user')
$owner = $me.login
Write-Host ('   user: ' + $owner)

Write-Host '== step 2: create repo ==' -ForegroundColor Cyan
$repoUri = $api + '/repos/' + $owner + '/' + $RepoName
$repo = $null
$exists = $false
try {
    $repo = Invoke-Api -Method 'Get' -Uri $repoUri
    $exists = $true
    Write-Host ('   repo exists: ' + $repo.html_url)
}
catch {
    $exists = $false
}

if (-not $exists) {
    $privateFlag = $false
    if ($Private) { $privateFlag = $true }
    $newRepo = @{
        name        = $RepoName
        private     = $privateFlag
        auto_init   = $true
        description = 'GKI kernel builder for OPPO Find X9 (PLJ110) / MT6993 / Android 16'
        has_issues  = $true
        has_wiki    = $false
    }
    $repo = Invoke-Api -Method 'Post' -Uri ($api + '/user/repos') -Payload $newRepo
    Write-Host ('   created: ' + $repo.html_url)
}
$branch = $repo.default_branch
Write-Host ('   default branch: ' + $branch)

Write-Host '== step 3: upload files ==' -ForegroundColor Cyan
$root = (Get-Location).Path
$skipDirs = @('src', 'out', '.tools', 'work', '.git')

$files = @()
foreach ($f in (Get-ChildItem -Recurse -File)) {
    $rel = $f.FullName.Substring($root.Length + 1)
    $parts = $rel -split '\\'
    if ($skipDirs -contains $parts[0]) { continue }
    $files += $f
}

foreach ($f in $files) {
    $rel = $f.FullName.Substring($root.Length + 1)
    $rel = $rel.Replace('\', '/')
    $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($f.FullName))
    $body = @{
        message = 'add ' + $rel
        content = $b64
        branch  = $branch
    }

    $fileUri = $api + '/repos/' + $owner + '/' + $RepoName + '/contents/' + $rel
    try {
        $exist = Invoke-Api -Method 'Get' -Uri $fileUri
        if ($exist.sha) { $body['sha'] = $exist.sha }
    }
    catch {
        # 404: new file
    }

    Invoke-Api -Method 'Put' -Uri $fileUri -Payload $body | Out-Null
    Write-Host ('   OK  ' + $rel)
}

Write-Host '== step 4: dispatch workflow ==' -ForegroundColor Cyan
if ($RunWorkflow) {
    Start-Sleep -Seconds 5
    $avb = 'none'
    if ($PackBoot) { $avb = 'erase' }
    $pack = 'false'
    if ($PackBoot) { $pack = 'true' }

    $inputs = @{
        build_engine       = $Engine
        kernel_commit      = $KernelCommit
        build_number       = $BuildNumber
        kernel_suffix      = ''
        manifest_commit    = ''
        boot_img_url       = $BootImgUrl
        avb_mode           = $avb
        pack_boot          = $pack
        allow_kmi_mismatch = 'false'
    }
    $dispatch = @{
        ref    = $branch
        inputs = $inputs
    }
    $wfUri = $api + '/repos/' + $owner + '/' + $RepoName + '/actions/workflows/build-gki-findx9.yml/dispatches'
    Invoke-Api -Method 'Post' -Uri $wfUri -Payload $dispatch | Out-Null
    Write-Host ('   dispatched: engine=' + $Engine + ' pack_boot=' + $pack)

    Start-Sleep -Seconds 10
    $runs = Invoke-Api -Method 'Get' -Uri ($api + '/repos/' + $owner + '/' + $RepoName + '/actions/runs?per_page=3')
    foreach ($r in $runs.workflow_runs) {
        Write-Host ('   run ' + $r.id + '  ' + $r.status + '  ' + $r.html_url)
    }
}
else {
    Write-Host '   skipped (no -RunWorkflow)'
}

Write-Host ''
Write-Host ('repo:    ' + $repo.html_url) -ForegroundColor Green
Write-Host ('actions: ' + $repo.html_url + '/actions') -ForegroundColor Green