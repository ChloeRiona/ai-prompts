#requires -Version 7.2
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateRange(1,2147483647)][int]$PrId,
    [ValidateRange(1,2147483647)][int]$BuildId,
    [Parameter(Mandatory)][string]$Profile
)
$ErrorActionPreference = 'Stop'
$cfg = Get-Content -LiteralPath $Profile -Raw | ConvertFrom-Json
foreach ($key in 'organization','project','repositoryId','checkout','pipelineId','sourceRoot','reportRoot','testStep','publishStep') {
    if ([string]::IsNullOrWhiteSpace($cfg.$key)) { throw "Missing profile field: $key" }
}
if (!$cfg.sourceRoot.EndsWith('/') -or !$cfg.reportRoot.EndsWith('/')) { throw 'Root mappings must end in /' }

function Read-AzJson {
    $raw = az @args --org $cfg.organization --only-show-errors -o json | Out-String
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI failed: $($args[0..2] -join ' ')" }
    $start = [regex]::Match($raw,'(?m)^\s*[\[{]')
    if (!$start.Success) { throw 'No Azure JSON response' }
    $raw.Substring($start.Index) | ConvertFrom-Json -NoEnumerate
}
function Read-Git {
    $output = git --no-pager -C $cfg.checkout @args
    if ($LASTEXITCODE -ne 0) { throw "Git $($args[0]) failed. Verify clone and exact objects." }
    $output
}
function Read-Snapshot {
    $pr = Read-AzJson repos pr show --id $PrId
    if ($pr.pullRequestId -ne $PrId -or $pr.repository.id -ne $cfg.repositoryId -or
        $pr.repository.project.name -ne $cfg.project -or $pr.lastMergeSourceCommit.commitId -notmatch '^[a-f0-9]{40}$' -or
        $pr.lastMergeTargetCommit.commitId -notmatch '^[a-f0-9]{40}$' -or $pr.sourceRefName -notmatch '^refs/heads/') {
        throw 'PR identity or snapshot missing or incompatible with profile'
    }
    $pr
}
function Read-Report([int]$Id, [string]$Artifact) {
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("review-$([guid]::NewGuid()).zip")
    try {
        az devops invoke --area build --resource artifacts --route-parameters "project=$($cfg.project)" "buildId=$Id" `
            --query-parameters "artifactName=$Artifact" --accept-media-type application/zip --out-file $tmp `
            --org $cfg.organization --only-show-errors -o none
        if ($LASTEXITCODE -ne 0) { throw "Artifact download failed for build $Id" }
        $zip = [IO.Compression.ZipFile]::OpenRead($tmp)
        try {
            $entries = @($zip.Entries | Where-Object Name -eq 'Cobertura.xml')
            if ($entries.Count -ne 1) { throw "Expected one Cobertura.xml, found $($entries.Count)" }
            $result.xmlPath = $entries[0].FullName
            $settings = [Xml.XmlReaderSettings]::new()
            $settings.MaxCharactersInDocument = 64MB
            # Cobertura includes a DOCTYPE; ignore it without resolving external resources.
            $settings.DtdProcessing = 'Ignore'
            $settings.XmlResolver = $null
            $settings.CloseInput = $true
            $reader = [Xml.XmlReader]::Create($entries[0].Open(), $settings)
            try {
                $xml = [xml]::new()
                $xml.Load($reader)
                if (!$xml.SelectSingleNode('/coverage/packages/package/classes/class')) { throw 'Missing Cobertura classes' }
                $xml
            } finally { $reader.Dispose() }
        } finally { $zip.Dispose() }
    } finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp } }
}
function Measure-Class($Type, [string]$File) {
    $lines = @($Type.SelectNodes('lines/line'))
    $missed = @()
    $partial = @()
    $branches = $covered = 0
    foreach ($line in $lines) {
        if ($line.hits -notmatch '^\d+$' -or $line.number -notmatch '^[1-9]\d*$' -or $line.branch -notmatch '^(true|false)$') {
            throw "Invalid line data for $File"
        }
        if ([int]$line.hits -eq 0) { $missed += [int]$line.number }
        if ($line.branch -eq 'true') {
            if ($line.'condition-coverage' -notmatch '\((\d+)/([1-9]\d*)\)$') { throw "Missing branch counts in $File" }
            $hits = [int]$Matches[1]
            $total = [int]$Matches[2]
            if ($hits -gt $total) { throw "Invalid branch counts in $File" }
            $branches += $total
            $covered += $hits
            if ($hits -lt $total) { $partial += "$($line.number): $hits/$total" }
        }
    }
    $state = if (!$lines.Count) { 'NotVerified' }
             elseif ($missed.Count -or $partial.Count) { 'Fail' }
             elseif ($Type.'line-rate' -ne '1' -or ($branches -and $Type.'branch-rate' -ne '1')) { 'NotVerified' }
             else { 'Pass' }
    [ordered]@{file=$File; type=$Type.name; lines="$($lines.Count-$missed.Count)/$($lines.Count)"
        branches=if ($branches) {"$covered/$branches"} else {'N/A'}
        missedLines=$missed; partialBranches=$partial; state=$state}
}

$pr = Read-Snapshot
$source = $pr.lastMergeSourceCommit.commitId
$target = $pr.lastMergeTargetCommit.commitId
$bases = @(Read-Git merge-base --all $target $source)
if ($bases.Count -ne 1) { throw 'No unique merge base' }
$files = @(Read-Git diff --name-only --diff-filter=ACMRT $bases[0] $source -- $cfg.sourceRoot |
    Where-Object { $_ -match '\.cs$' })
$result = [ordered]@{pr=$PrId; source=$source; target=$target; mergeBase=$bases[0]; pipeline=$cfg.pipelineId
    state='NotVerified'; files=$files; rejected=@(); classes=@(); unmatched=@()}
if (!$files.Count) {
    $result.state='NoChangedCSharpInConfiguredRoot'
    $result | ConvertTo-Json -Depth 8
    return
}
if ($BuildId) {
    $runs = @(Read-AzJson pipelines build show --id $BuildId --project $cfg.project)
} else {
    if ($pr.sourceRefName -notmatch '^refs/heads/[\w./-]+$') { throw 'Use -BuildId for nonstandard branch names' }
    $runs = Read-AzJson pipelines runs list --pipeline-ids $cfg.pipelineId --branch $pr.sourceRefName --top 50 --project $cfg.project
    $result.search = 'Latest 50 runs on source branch; specify -BuildId for older evidence'
}
foreach ($run in ($runs | Sort-Object queueTime -Descending)) {
    $id = [int]$run.id
    if ($run.sourceVersion -ne $source -or $run.repository.id -ne $cfg.repositoryId -or
        $run.definition.id -ne $cfg.pipelineId -or $run.sourceBranch -cne $pr.sourceRefName) {
        if ($BuildId) { throw 'Requested build does not match PR source, branch, repository and pipeline' }
        continue
    }
    if ($run.status -ne 'completed' -or $run.result -ne 'succeeded') {
        $result.rejected += "${id}: $($run.status) $($run.result)"
        continue
    }
    $timeline = Read-AzJson devops invoke --area build --resource timeline --route-parameters "project=$($cfg.project)" "buildId=$id"
    if (!$timeline.records) { throw "Missing timeline for $id" }
    $tasks = @($timeline.records | Where-Object { $_.type -eq 'Task' -and $_.result -eq 'succeeded' })
    if ($cfg.testStep -notin $tasks.name -or $cfg.publishStep -notin $tasks.name) {
        $result.rejected += "${id}: successful test and coverage tasks not both found"
        continue
    }
    $artifacts = Read-AzJson pipelines runs artifact list --run-id $id --project $cfg.project
    $reports = @($artifacts | Where-Object { $_.resource.type -eq 'Container' -and $_.name -eq "Code Coverage Report_$id" })
    if ($reports.Count -ne 1) { $result.rejected += "${id}: missing or ambiguous coverage artifact"; continue }
    $result.build = $id
    $result.reason = $run.reason
    $result.artifact = $reports[0].name
    $summary = Read-AzJson devops invoke --area test --resource resultSummaryByBuild --route-parameters "project=$($cfg.project)" --query-parameters "buildId=$id" --api-version 7.1-preview
    $result.testOutcomes = @($summary.aggregatedResultsAnalysis.resultsByOutcome.PSObject.Properties.Value | Select-Object outcome,count)
    $doc = Read-Report $id $result.artifact
    $root = $doc.DocumentElement
    $result.solution = [ordered]@{lines="$($root.'lines-covered')/$($root.'lines-valid')"; branches="$($root.'branches-covered')/$($root.'branches-valid')"}
    $types = $doc.SelectNodes('/coverage/packages/package/classes/class')
    foreach ($file in $files) {
        $path = $cfg.reportRoot + $file.Substring($cfg.sourceRoot.Length)
        $matchesForFile = @($types | Where-Object { $_.filename.Replace('\','/') -ceq $path })
        if (!$matchesForFile.Count) { $result.unmatched += $file; continue }
        if (($matchesForFile.name | Sort-Object -Unique).Count -ne $matchesForFile.Count) { throw "Ambiguous class match: $file" }
        foreach ($type in $matchesForFile) { $result.classes += Measure-Class $type $file }
    }
    $result.state = if ('Fail' -in $result.classes.state) { 'CoverageShortfall' }
        elseif ($result.unmatched.Count -or 'NotVerified' -in $result.classes.state) { 'NeedsSourceCheck' }
        else { 'MeasuredClassesPass' }
    break
}
$latest = Read-Snapshot
if ($latest.lastMergeSourceCommit.commitId -ne $source -or $latest.lastMergeTargetCommit.commitId -ne $target) {
    throw 'PR moved during coverage collection; re-run before using evidence'
}
$result | ConvertTo-Json -Depth 8
