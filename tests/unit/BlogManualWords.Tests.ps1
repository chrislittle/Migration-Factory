#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# BLOG-MANUAL-1 (2026-12-10): a review of a blog post about the product found
# words in the manual that promised more than the product does, or used a
# name Azure does not use:
#   - "The product can roll back every machine." A rollback starts on a
#     failure, and it can stop: six stop reasons say so. The manual now says
#     the rollback is automatic, and a section lists the cases where it stops.
#   - "the four phases Microsoft recommends". Microsoft names no four phases:
#     its v5 page has four steps, its v6 and v7 page five.
#   - "its unique ID in Azure", "the links from other services". Azure's name
#     is the resource ID; the links were an invented phrase.
#   - "system-assigned identity". Azure's name is system-assigned managed
#     identity.
# These tests hold the new words, and hold the rollback table to the stop
# reasons it summarizes, so a change to a stop reason fails here.
BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    $script:manual   = Join-Path $script:repoRoot 'docs' 'manual'
    function Get-BlogManualPage([string]$Rel) { Get-Content (Join-Path $script:manual $Rel) -Raw }
    $script:reasons = @((Get-Content (Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'data' 'stop-reasons.json') -Raw | ConvertFrom-Json).reasons)
    if (-not $script:reasons.Count) {
        $script:reasons = @(Get-Content (Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'data' 'stop-reasons.json') -Raw | ConvertFrom-Json)
    }
}

Describe 'BLOG-MANUAL-1: the rollback promise' {
    It 'no manual page says the product can roll back every machine: <Rel>' -TestCases @(
        @{ Rel = 'README.md' }
        @{ Rel = 'understand/what-it-does.md' }
        @{ Rel = 'images/journey.svg' }
    ) {
        $text = Get-BlogManualPage $Rel
        $text | Should -Not -Match '(?i)roll back every machine'
        $text | Should -Match 'On a failure, the product rolls the machine back'
    }

    It 'the two pages that state the rule link the section where a rollback stops: <Rel>' -TestCases @(
        @{ Rel = 'README.md'; Link = 'understand/safety-copies.md#when-a-rollback-stops' }
        @{ Rel = 'understand/what-it-does.md'; Link = 'safety-copies.md#when-a-rollback-stops' }
        @{ Rel = 'reference/before-a-machine-moves.md'; Link = '../understand/safety-copies.md#when-a-rollback-stops' }
        @{ Rel = 'understand/how-a-machine-moves.md'; Link = 'safety-copies.md#when-a-rollback-stops' }
    ) {
        $text = Get-BlogManualPage $Rel
        $text | Should -Match ([regex]::Escape("A rollback can stop before it completes: see [When a rollback stops]($Link)"))
    }

    It 'no page promises the outcome of every rollback: <Rel>' -TestCases @(
        @{ Rel = 'reference/before-a-machine-moves.md'; Old = 'Any failure after the product touches a machine rolls the machine back' }
        @{ Rel = 'understand/how-a-machine-moves.md'; Old = 'on each network interface. The machine starts again as it was.' }
        @{ Rel = 'understand/safety-copies.md'; Old = 'The product keeps the safety copies and the old disks. The machine never starts with disks from two moments.' }
    ) {
        (Get-BlogManualPage $Rel) | Should -Not -Match ([regex]::Escape($Old))
    }

    It 'the rollback paragraph of How a machine moves says the rollback is automatic, and starts the machine only when it completes' {
        $text = Get-BlogManualPage 'understand/how-a-machine-moves.md'
        $text | Should -Match ([regex]::Escape('the product rolls the machine back automatically from the first safety copy.'))
        $text | Should -Match ([regex]::Escape('When the rollback completes, the machine starts again as it was.'))
        (Get-BlogManualPage 'reference/before-a-machine-moves.md') | Should -Match ([regex]::Escape('| Rollback is automatic. On a failure after the product changed the machine, the product rolls the machine back'))
    }
}

Describe 'BLOG-MANUAL-1: When a rollback stops, held to the stop reasons' {
    BeforeAll {
        $page = Get-BlogManualPage 'understand/safety-copies.md'
        $start = $page.IndexOf('## When a rollback stops')
        $end = if ($start -ge 0) { $page.IndexOf("`n## ", $start + 5) } else { -1 }
        $script:section = if ($start -ge 0 -and $end -gt $start) { $page.Substring($start, $end - $start) } else { '' }
        $script:rows = @($script:section -split "`r?`n" | Where-Object { $_ -match '^\| ' -and $_ -notmatch '^\| What stopped it' })
        # The row of each stop reason, by the words of its first cell.
        $script:rowOf = [ordered]@{
            rollbackNoCapacity           = 'Azure has no capacity for the original size'
            rollbackSizeRefused          = 'Azure refuses the original size'
            dataDiskSwapRefused          = 'Azure does not swap a data disk back'
            previewRollbackNotRegistered = 'The preview feature VMTempDiskResizePreview is not registered'
            volumesNotBack               = 'A volume is not mounted after the rollback'
            rollbackFailed               = 'Another step of the rollback fails'
        }
    }

    It 'the section comes right after the two copies' {
        $page = Get-BlogManualPage 'understand/safety-copies.md'
        $script:section | Should -Not -BeNullOrEmpty
        $page.IndexOf('## The two copies') | Should -BeLessThan $page.IndexOf('## When a rollback stops')
        $page.IndexOf('## When a rollback stops') | Should -BeLessThan $page.IndexOf('## Rollback disks')
    }

    It 'it has one row for each of the six stop reasons, and no other row' {
        $script:rows.Count | Should -Be 6
        foreach ($code in $script:rowOf.Keys) {
            @($script:rows | Where-Object { $_.StartsWith('| ' + $script:rowOf[$code] + ' |') }).Count | Should -Be 1 -Because "the row of $code"
        }
    }

    It 'every control a row names is a control its stop reason names: <Code>' -TestCases @(
        @{ Code = 'rollbackNoCapacity' }
        @{ Code = 'rollbackSizeRefused' }
        @{ Code = 'dataDiskSwapRefused' }
        @{ Code = 'previewRollbackNotRegistered' }
        @{ Code = 'volumesNotBack' }
        @{ Code = 'rollbackFailed' }
    ) {
        $reason = @($script:reasons | Where-Object { $_.code -eq $Code })
        $reason.Count | Should -Be 1 -Because "$Code must be a stop reason"
        $row = @($script:rows | Where-Object { $_.StartsWith('| ' + $script:rowOf[$Code] + ' |') }) | Select-Object -First 1
        $row | Should -Not -BeNullOrEmpty
        $cells = @($row.Trim('|', ' ') -split '\s\|\s')
        $cells.Count | Should -Be 3
        $labels = @([regex]::Matches($cells[2], '\*\*([^*]+)\*\*') | ForEach-Object { $_.Groups[1].Value })
        foreach ($l in $labels) { [string]$reason[0].whatToDo | Should -Match ([regex]::Escape($l)) -Because "the row of $Code names $l" }
        # A support request the stop reason asks for comes first in the row too.
        $support = 'If Azure restricts the size for your subscription, open an Azure support request to remove the restriction.'
        if ([string]$reason[0].whatToDo -match [regex]::Escape($support)) { $cells[2] | Should -Match ([regex]::Escape($support)) }
        # Each restore a row asks for is from the first copy, as the stop reason says.
        if ($cells[2] -match 'Restore this machine') {
            $cells[2] | Should -Match ([regex]::Escape('**Restore this machine** with the copy **Before the migration**'))
            [string]$reason[0].whatToDo | Should -Match 'Before the migration'
        }
        # SWAP-UNRECORDED-FINISH-WORDS-1: a reason that keys its way on words of
        # the error names the same condition in the row, and its "Otherwise" way.
        $when = [regex]::Match([string]$reason[0].whatToDo, 'If the error says that ([^,]+), use ([^.]+)\.')
        if ($when.Success) {
            $cells[2] | Should -Match ([regex]::Escape("If the error says that $($when.Groups[1].Value), use **$($when.Groups[2].Value)**"))
        }
        $otherwise = [regex]::Match([string]$reason[0].whatToDo, 'If the error does not say that ([^,]+), use ([^.]+?)\.')
        if ($otherwise.Success) {
            $cells[2] | Should -Match ([regex]::Escape("If the error does not say that $($otherwise.Groups[1].Value), use **$($otherwise.Groups[2].Value)**."))
        }
        # A step the reason asks for before the restore is in the row too.
        foreach ($step in @([regex]::Matches([string]$reason[0].whatToDo, 'Before the restore, [^.]+\.|If the Azure portal shows [^.]+\.') | ForEach-Object { $_.Value })) {
            $cells[2] | Should -Match ([regex]::Escape($step))
        }
    }

    It 'SWAP-UNRECORDED-FINISH-WORDS-1: the data disk row keys Restore this machine on the words of the error, and Finish the rollback is the other way' {
        $reason = @($script:reasons | Where-Object { $_.code -eq 'dataDiskSwapRefused' })[0]
        [string]$reason.whatToDo | Should -Match 'If the error says that the product could not write its record of these data disks, use Restore this machine\.'
        $row = @($script:rows | Where-Object { $_.StartsWith('| ' + $script:rowOf['dataDiskSwapRefused'] + ' |') }) | Select-Object -First 1
        $cells = @($row.Trim('|', ' ') -split '\s\|\s')
        $cells[2] | Should -Be 'Read the error. If the error says that the product could not write its record of these data disks, use **Restore this machine** with the copy **Before the migration**. Before the restore, examine each LUN that the error says has no disk, or that the product did not read. If the Azure portal shows no disk on that LUN, attach the disk that the error names for it. If the error does not say that the product could not write its record, use **Finish the rollback**.'
    }

    It 'the machine column says what the stop reason says of the machine: <Code>' -TestCases @(
        @{ Code = 'rollbackNoCapacity'; Words = 'It is on its original size, with each disk back from the first copy. It is stopped.' }
        @{ Code = 'rollbackSizeRefused'; Words = 'It is stopped on its new size. Its disks are as the move left them.' }
        @{ Code = 'dataDiskSwapRefused'; Words = 'It is stopped. Each other disk is back from the first copy.' }
        @{ Code = 'previewRollbackNotRegistered'; Words = 'It is on its new size.' }
        @{ Code = 'volumesNotBack'; Words = 'It shows **Needs attention**.' }
        @{ Code = 'rollbackFailed'; Words = 'It is not as it was.' }
    ) {
        $reason = @($script:reasons | Where-Object { $_.code -eq $Code })[0]
        $row = @($script:rows | Where-Object { $_.StartsWith('| ' + $script:rowOf[$Code] + ' |') }) | Select-Object -First 1
        $cells = @($row.Trim('|', ' ') -split '\s\|\s')
        $cells[1] | Should -Be $Words
        # Only the capacity stop leaves the machine as it was; every other row is a machine the stop left changed.
        $expected = if ($Code -eq 'rollbackNoCapacity') { 'restored' } else { 'changed' }
        [string]$reason.machine | Should -Be $expected
    }
}

Describe 'BLOG-MANUAL-1: Azure names, not invented ones, in the manual' {
    BeforeAll {
        $script:pages = @(Get-ChildItem $script:manual -Recurse -File -Include '*.md', '*.svg' | Where-Object { $_.FullName -notmatch '[\\/]vendor[\\/]' })
    }

    It 'the manual has pages to read' {
        $script:pages.Count | Should -BeGreaterThan 40 -Because 'a check that reads no page cannot fail'
    }

    It 'no page says system-assigned identity: Azure says system-assigned managed identity' {
        $bad = foreach ($f in $script:pages) {
            if ((Get-Content $f.FullName -Raw) -match '(?i)system-assigned identit') { $f.Name }
        }
        $bad -join ', ' | Should -BeNullOrEmpty
    }

    It 'no page says the four phases, or the unique ID in Azure' {
        $bad = foreach ($f in $script:pages) {
            $text = Get-Content $f.FullName -Raw
            foreach ($k in 'four phases', 'unique ID in Azure') { if ($text -match "(?i)$([regex]::Escape($k))") { "$($f.Name): $k" } }
        }
        $bad -join ', ' | Should -BeNullOrEmpty
    }

    # DASH-ROLLBACK-WORDS-1 (2026-12-11): the copy of the in-place upgrade
    # table was the last place; the table now says the resource ID.
    It 'no page says the links from other services' {
        $bad = foreach ($f in $script:pages) {
            if ((Get-Content $f.FullName -Raw) -match '(?i)links from other services') { $f.Name }
        }
        $bad -join ', ' | Should -BeNullOrEmpty
    }

    # DASH-ROLLBACK-WORDS-1: the table in Plan a migration is a copy of the
    # facts behind the (?) of the counts line, and the Rollback row sentence
    # quotes the Rollback row of Details. Both are read from the page, so the
    # manual follows the page.
    It 'Plan a migration copies the words of the page for the Rollback and What carries over rows' {
        $wizard = Get-Content (Join-Path $script:repoRoot 'src' 'dashboard' 'wizard.js') -Raw
        $inPlace = [regex]::Match($wizard, "vRollbackInPlace: '([^']+)'").Groups[1].Value
        $preview = [regex]::Match($wizard, "vRollbackPreview: '([^']+)'").Groups[1].Value
        $facts = $wizard.Substring($wizard.IndexOf('tMethodFacts: {'))
        $facts = $facts.Substring(0, $facts.IndexOf("`n  },"))
        $carries = @([regex]::Matches($facts, "carries: '([^']+)'") | ForEach-Object { $_.Groups[1].Value })
        $inPlace | Should -Be 'Automatic, on a failure. Back to the original size, same machine.'
        $preview | Should -Be 'Automatic, on a failure. Back to the original size, same machine, while the preview feature stays registered.'
        $carries.Count | Should -Be 2
        $carries | ForEach-Object { $_ | Should -Be 'The machine, its resource ID and its extensions.' }
        $plan = Get-BlogManualPage 'use/plan.md'
        $plan | Should -Match ('(?m)^' + [regex]::Escape("| Rollback | $inPlace | $preview |") + '\r?$')
        $plan | Should -Match ('(?m)^' + [regex]::Escape("| What carries over | $($carries[0]) | $($carries[1]) |") + '\r?$')
        $plan | Should -Match ([regex]::Escape("The **Rollback** row says **$inPlace** for an in-place upgrade. For an in-place upgrade (Preview) it says **$preview**"))
        $plan | Should -Not -Match '(?m)^\| Rollback \| Yes\.'
    }
}

Describe 'BLOG-MANUAL-1: what a move keeps, and what the product does not do' {
    It 'How a machine moves lists what a move keeps and what can change' {
        $text = Get-BlogManualPage 'understand/how-a-machine-moves.md'
        $text | Should -Match ([regex]::Escape('So the machine keeps its resource ID, its system-assigned managed identity, its extensions and its role assignments.'))
        $text | Should -Match ([regex]::Escape('**What a move keeps.** The machine keeps:'))
        $text | Should -Match 'the private IP address of each IP configuration'
        $text | Should -Match ([regex]::Escape('Each public IP address with the allocation method Static. Every Standard SKU public IP address is static.'))
        $text | Should -Match ([regex]::Escape('**What can change.**'))
        $text | Should -Match ([regex]::Escape('A Basic SKU public IP address with the allocation method Dynamic can change when the move stops the machine.'))
        $text | Should -Match ([regex]::Escape('(../reference/before-a-machine-moves.md#a-dynamic-public-ip-address)'))
        (Get-BlogManualPage 'reference/before-a-machine-moves.md') | Should -Match '(?m)^## A dynamic public IP address$' -Because 'the link must land on a heading'
    }

    It 'What can change names: <What>' -TestCases @(
        @{ What = 'the temporary disk'; Line = '- The temporary disk is empty after the move, because the move puts the machine in the power state Stopped (deallocated). See [Why a machine stopped](../reference/stop-reasons.md).' }
        @{ What = 'the disk controller'; Line = '- On v6 and v7, the disk controller changes from SCSI to NVMe.' }
        @{ What = 'accelerated networking'; Line = '- The product turns on accelerated networking for the primary network interface.' }
        @{ What = 'the capacity reservation group'; Line = '- On a wave with an on-demand capacity reservation, the machine joins the capacity reservation group of the wave. A release of the on-demand capacity reservation removes the machine from that group. See [Release an on-demand capacity reservation](../use/capacity.md#release-an-on-demand-capacity-reservation).'; Page = 'use/capacity.md'; Heading = '## Release an on-demand capacity reservation' }
    ) {
        $text = Get-BlogManualPage 'understand/how-a-machine-moves.md'
        $from = $text.IndexOf('**What can change.**')
        $from | Should -BeGreaterThan 0
        $to = $text.IndexOf("`n`n", $text.IndexOf("`n- ", $from))
        $block = $text.Substring($from, $(if ($to -gt $from) { $to - $from } else { $text.Length - $from }))
        $block | Should -Match ('(?m)^' + [regex]::Escape($Line) + '\r?$')
        if ($Page) { (Get-BlogManualPage $Page) | Should -Match ('(?m)^' + [regex]::Escape($Heading) + '\r?$') -Because 'the link must land on a heading' }
    }

    It 'What this product does says first that it does not redeploy from an image' {
        $text = Get-BlogManualPage 'understand/what-it-does.md'
        $m = [regex]::Match($text, '(?s)## What it does not do.*?\r?\n\r?\n.*?\r?\n\r?\n- ([^\r\n]+)')
        $m.Success | Should -BeTrue
        $m.Groups[1].Value | Should -Be 'It does not redeploy a machine from an image. For a machine that you can rebuild, Microsoft recommends that method. The product does the in-place upgrade, for a machine that you cannot practically rebuild.'
    }

    It 'Checks before a machine moves says the product does not check the workload' {
        $text = Get-BlogManualPage 'reference/before-a-machine-moves.md'
        $m = [regex]::Match($text, '(?s)### After the move\r?\n\r?\n- ([^\r\n]+)')
        $m.Groups[1].Value | Should -Match '^Your application, its dependencies and its service levels\. .* It does not check the workload that runs on it\.$'
    }

    It 'Read an assessment says that an assessment is not a go for today' {
        $text = Get-BlogManualPage 'use/read-an-assessment.md'
        $text | Should -Match ([regex]::Escape('An assessment says which targets a machine can take. It does not say that the machine can move today.'))
    }

    It 'the manual names the modern sizes and Microsoft Learn as the source' {
        (Get-BlogManualPage 'README.md') | Should -Match 'from older sizes to modern sizes'
        foreach ($rel in 'README.md', 'understand/what-it-does.md') {
            $text = Get-BlogManualPage $rel
            $text | Should -Match ([regex]::Escape("It follows the phases of Microsoft's modernization guidance on Microsoft Learn"))
            $text | Should -Match ([regex]::Escape('Where this manual and Microsoft Learn differ, follow Microsoft Learn.'))
        }
    }
}

Describe 'BLOG-MANUAL-1: Plan a migration states the checks every target size passes' {
    It 'each check has the reason code the planner gives and the words the step shows: <Code>' -TestCases @(
        @{ Code = 'smaller-than-source'; Line = 'The size has at least the vCPUs and the memory of the machine. A constrained vCPU size has fewer active vCPUs on purpose, and it keeps the memory.' }
        @{ Code = 'too-few-nics'; Line = 'The size holds the network interfaces and the data disks of the machine.' }
        @{ Code = 'too-few-data-disks'; Line = 'The size holds the network interfaces and the data disks of the machine.' }
        @{ Code = 'gen1-no-size'; Line = 'The size takes the generation of the machine. v6 and v7 take Generation 2 only.' }
        @{ Code = 'not-in-region'; Line = 'The region offers the size.' }
    ) {
        $plan = Get-BlogManualPage 'use/plan.md'
        $plan | Should -Match ([regex]::Escape('Every target size passes these checks. If a size does not pass, the step does not offer it, and **Details** say why:'))
        $plan | Should -Match ('(?m)^- ' + [regex]::Escape($Line) + '\r?$')
        $plan | Should -Match ([regex]::Escape('If Azure does not report a limit of a size, the product does not refuse the size for that limit.')) -Because 'Planner.ps1 plans a size with no limit as not verified'
        $planner = Get-Content (Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'Private' 'plan' 'Planner.ps1') -Raw
        $planner | Should -Match ("Code = '" + [regex]::Escape($Code) + "'") -Because 'the planner refuses a size with this code'
        $wizard = Get-Content (Join-Path $script:repoRoot 'src' 'dashboard' 'wizard.js') -Raw
        $wizard | Should -Match ("'" + [regex]::Escape($Code) + "':") -Because 'Details put the code in words'
    }
}

# BLOG-V5-WORDS-1 (2026-12-10): a review of the same blog post asked that v5
# read as a target that Microsoft fully supports, not as the series to take
# when v6 and v7 do not fit. Microsoft's lifecycle overview says a series in
# the Extended stage is fully supported, and that Current and Extended sizes
# are both modern sizes. Its v5 page calls v5 the smoothest transition for
# existing workloads. These tests hold the new words, and hold the sibling
# pages that called v5 the series that "changes the least".
Describe 'BLOG-V5-WORDS-1: v5 is a target in its own right' {
    It 'When to choose v5 starts with v5 as a target that Microsoft fully supports, with the link to its v5 page' {
        $text = Get-BlogManualPage 'understand/what-it-does.md'
        $m = [regex]::Match($text, '## When to choose v5\r?\n\r?\n([^\r\n]+)')
        $m.Success | Should -BeTrue
        $m.Groups[1].Value | Should -Be 'v5 is a target in its own right. Microsoft fully supports v5, and calls it the smoothest transition for existing workloads. A move to v5 is a resize that keeps the SCSI disk controller. See [Microsoft: modernize to the v5 series](https://learn.microsoft.com/azure/virtual-machines/sizes/lifecycle/sizes-v5-modernization-overview). The product does not prepare the operating system for NVMe, and it does not change the disk controller.'
    }

    It 'the lifecycle bullet of What v5 does not give you names the Current stage, and says Microsoft fully supports both stages' {
        $text = Get-BlogManualPage 'understand/what-it-does.md'
        $text | Should -Not -Match ([regex]::Escape('A lifecycle stage that may not change.'))
        $text | Should -Match ('(?m)^- ' + [regex]::Escape('**The Current stage.** Microsoft puts v6 and v7 in its Current stage and v5 in its Extended stage. Microsoft fully supports both stages. A move from v4 to v5 stays in Extended. A move from v3 or older leaves End of Life.'))
    }

    It 'the Lifecycle stage row of Words says Microsoft fully supports Current and Extended, and calls both modern sizes' {
        $row = @((Get-BlogManualPage 'understand/words.md') -split "`r?`n" | Where-Object { $_ -match '^\| Lifecycle stage \|' })
        $row.Count | Should -Be 1
        $row[0] | Should -Match ([regex]::Escape('A series in End of Life has a retirement date. Microsoft fully supports a series in Current or Extended, and calls both of them modern sizes. |'))
        $row[0] | Should -Not -Match '(?i)no retirement|not retire' -Because "Microsoft's page does not say that an Extended series has no retirement near"
    }

    It 'no sibling page gives "changes the least" as the reason for v5: <Rel>' -TestCases @(
        @{ Rel = 'README.md'; Says = 'v5 is a target in its own right, and Microsoft fully supports it.' }
        @{ Rel = 'reference/limits.md'; Says = 'v5 is a target in its own right, and Microsoft fully supports it.' }
        @{ Rel = 'use/plan.md'; Says = '**v5** is a target in its own right, and Microsoft fully supports it.' }
    ) {
        $text = Get-BlogManualPage $Rel
        $text | Should -Not -Match '(?i)changes the least'
        $text | Should -Match ([regex]::Escape($Says))
    }
}