. (Join-Path $PSScriptRoot '../../ResolveJsonReference.ps1')
. (Join-Path $PSScriptRoot '../../ReadManifest.ps1')

function Get-ProjectToolsGuid([string]$Identity) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Identity))
    } finally {
        $sha.Dispose()
    }
    return '{' + ([Guid]::new([byte[]]$bytes[0..15])).ToString().ToUpperInvariant() + '}'
}

function Get-ProjectToolsRelativePath([string]$Directory, [string]$Path) {
    $baseUri = [Uri]::new($Directory.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar)
    $targetPath = if (Test-Path -LiteralPath $Path -PathType Container) {
        $Path.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    } else {
        $Path
    }
    $relative = [Uri]::UnescapeDataString($baseUri.MakeRelativeUri([Uri]::new($targetPath)).ToString()).Replace('/', '\').TrimEnd('\')
    if (-not $relative) {
        return '.'
    }
    return $relative
}

function Resolve-ProjectToolsPath([string]$Root, [string]$Path) {
    if (-not $Path -or $Path -match '[\\:$@%;\r\n]' -or @($Path.Split('/') | Where-Object {
        $_ -in @('', '.', '..')
    }).Count) {
        throw "Invalid repository path: $Path"
    }
    $absolute = [IO.Path]::GetFullPath((Join-Path $Root $Path))
    if (-not $absolute.StartsWith($Root.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Path outside repository: $Path"
    }
    return $absolute
}

function ConvertTo-ProjectToolsGlobRegex([string]$Pattern) {
    return '^' + [regex]::Escape($Pattern).Replace('\*\*/', '(?:.*/)?').Replace('\*\*', '.*').Replace('\*', '[^/]*').Replace('\?', '[^/]') + '$'
}

function ConvertTo-ProjectToolsFilterRules([string]$Root, $Rules) {
    if ($Rules -isnot [array]) {
        throw 'filters must be an array.'
    }
    foreach ($rule in $Rules) {
        if ($rule -isnot [pscustomobject] -or $rule.path -isnot [string] -or $rule.filter -isnot [string]) {
            throw 'Expected path and filter strings in each filters rule.'
        }
        foreach ($field in $rule.PSObject.Properties.Name) {
            if ($field -cnotin @('path', 'filter', 'preserveTree', 'match', 'planned')) {
                throw "Unknown filters rule field: $field"
            }
        }
        if ($rule.PSObject.Properties['preserveTree'] -and $rule.preserveTree -isnot [bool]) {
            throw "Expected boolean preserveTree for filters path: $($rule.path)"
        }
        if ($rule.filter -match '[\\:*?"<>|$@%;\r\n]' -or
            ($rule.filter -ne '' -and @($rule.filter.Split('/') | Where-Object {
                $_ -in @('', '.', '..')
            }).Count)) {
            throw "Invalid virtual filter folder: $($rule.filter)"
        }
        $pattern = $rule.path
        $projectRelative = $pattern.StartsWith('{projectDirectory}/', [StringComparison]::Ordinal)
        if ($projectRelative) {
            $pattern = $pattern.Substring('{projectDirectory}/'.Length)
        }
        $absolute = Resolve-ProjectToolsPath $Root ($pattern.Replace('*', '_').Replace('?', '_'))
        if (-not $projectRelative -and -not $rule.planned -and $pattern -notmatch '[*?]') {
            if (Test-Path -LiteralPath $absolute -PathType Container) {
                $pattern += '/**/*'
            } elseif (-not (Test-Path -LiteralPath $absolute -PathType Leaf)) {
                throw "Missing file or directory for filters path: $pattern"
            }
        }
        $wildcard = $pattern.IndexOfAny([char[]]'*?')
        $prefix = if ($wildcard -lt 0) {
            $pattern
        } else {
            $pattern.Substring(0, $wildcard)
        }
        $matchPattern = $rule.match
        $matchProjectRelative = $matchPattern -and $matchPattern.StartsWith('{projectDirectory}/', [StringComparison]::Ordinal)
        if ($matchProjectRelative) { $matchPattern = $matchPattern.Substring('{projectDirectory}/'.Length) }
        if ($matchPattern) {
            $null = Resolve-ProjectToolsPath $Root ($matchPattern.Replace('*', '_').Replace('?', '_'))
            $prefix = ($matchPattern -split '[*?]', 2)[0]
        }
        [pscustomobject]@{
            Regex = [regex](ConvertTo-ProjectToolsGlobRegex $pattern)
            ProjectRelative = $projectRelative
            BaseLength = $prefix.LastIndexOf('/') + 1
            Folder = $rule.filter
            PreserveTree = [bool]$rule.preserveTree
            MatchRegex = $(if ($matchPattern) { [regex](ConvertTo-ProjectToolsGlobRegex $matchPattern) })
            MatchProjectRelative = $matchProjectRelative
        }
    }
}

function Get-ProjectToolsFilter([string]$Path, $Rules, [string]$ProjectPath) {
    $projectDirectory = $ProjectPath.Replace('\', '/')
    $projectPrefix = $projectDirectory.Substring(0, $projectDirectory.LastIndexOf('/') + 1)
    $normalizedPath = $Path.Replace('\', '/')
    for ($index = $Rules.Count - 1; $index -ge 0; $index--) {
        $rule = $Rules[$index]
        $matchPath = $normalizedPath
        if ($rule.ProjectRelative) {
            if (-not $matchPath.StartsWith($projectPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                continue
            }
            $matchPath = $matchPath.Substring($projectPrefix.Length)
        }
        if (-not $rule.Regex.IsMatch($matchPath)) {
            continue
        }
        if ($rule.MatchRegex) {
            $matchPath = $normalizedPath
            if ($rule.MatchProjectRelative) {
                if (-not $matchPath.StartsWith($projectPrefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
                $matchPath = $matchPath.Substring($projectPrefix.Length)
            }
            if (-not $rule.MatchRegex.IsMatch($matchPath)) { continue }
        }
        $folder = $rule.Folder
        if ($rule.PreserveTree) {
            $relativeFolder = [IO.Path]::GetDirectoryName($matchPath.Substring($rule.BaseLength))
            if ($relativeFolder) {
                $folder = if ($folder) {
                    $folder + '/' + $relativeFolder
                } else {
                    $relativeFolder
                }
            }
        }
        return $folder.Replace('/', '\')
    }
    return ''
}

function Expand-ProjectToolsFiles($Root, $Patterns, $Excludes, [switch]$Ordinal) {
    if ($Patterns -isnot [Array]) {
        throw 'File selection must be an array.'
    }
    $selected = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($pattern in $Patterns) {
        if ($pattern -isnot [string]) {
            throw 'File patterns must be strings.'
        }
        $null = Resolve-ProjectToolsPath $Root ($pattern.Replace('*', '_').Replace('?', '_'))
        if ($pattern -notmatch '[*?]') {
            if (-not (Test-Path -LiteralPath (Join-Path $Root $pattern) -PathType Leaf)) {
                throw "Missing file: $pattern"
            }
            if (-not $selected.Add($pattern)) {
                throw "Duplicate file: $pattern"
            }
            continue
        }
        $prefix = $pattern.Substring(0, $pattern.IndexOfAny([char[]]'*?'))
        $directory = $prefix.Substring(0, $prefix.LastIndexOf('/') + 1).TrimEnd('/')
        $searchRoot = if ($directory) {
            Join-Path $Root $directory
        } else {
            $Root
        }
        $regex = ConvertTo-ProjectToolsGlobRegex $pattern
        [string[]]$filePaths = @(Get-ChildItem -LiteralPath $searchRoot -File -Recurse -ErrorAction Stop | ForEach-Object FullName)
        if ($Ordinal) {
            [Array]::Sort($filePaths, [StringComparer]::OrdinalIgnoreCase)
        } else {
            $filePaths = @($filePaths | Sort-Object)
        }
        foreach ($filePath in $filePaths) {
            $relative = $filePath.Substring($Root.Length + 1).Replace('\', '/')
            if ($relative -match '/(?:\.git|\.gradle|\.kotlin|!artifacts|!tools|bin|obj)/') {
                continue
            }
            if ($relative -cmatch $regex) {
                [void]$selected.Add($relative)
            }
        }
    }
    foreach ($exclude in $Excludes) {
        $null = Resolve-ProjectToolsPath $Root ($exclude.Replace('*', '_').Replace('?', '_'))
        $regex = ConvertTo-ProjectToolsGlobRegex $exclude
        foreach ($file in @($selected)) {
            if ($file -cmatch $regex) {
                [void]$selected.Remove($file)
            }
        }
    }
    return @($selected)
}

function Expand-ProjectToolsTemplate([string]$Template, [hashtable]$Values) {
    return [regex]::Replace($Template, '\{([a-zA-Z]+)(?::([a-z]+))?\}', {
        param($match)
        $field = $match.Groups[1].Value
        $value = [string]$Values[$field]
        if (-not $value) {
            throw "Unavailable placeholder '$field' in template '$Template'."
        }
        switch -CaseSensitive ($match.Groups[2].Value) {
            'upper' {
                return $value.ToUpperInvariant()
            }
            'title' {
                return $value.Substring(0, 1).ToUpperInvariant() + $value.Substring(1).ToLowerInvariant()
            }
            '' {
                return $value
            }
            default {
                throw "Unknown formatter in template '$Template'."
            }
        }
    })
}

function Assert-ProjectToolsProjectNames($Names, [string]$Label, [switch]$PathTemplate) {
    if ($Names -is [array]) {
        if (-not $Names.Count) {
            throw "Expected a nonempty rules array: $Label"
        }
        $fields = @('name', 'kind', 'projectType', 'artifact', 'variant', 'framework', 'platform', 'architecture')
        for ($index = 0; $index -lt $Names.Count; $index++) {
            $rule = $Names[$index]
            if ($rule -isnot [pscustomobject] -or @($rule.PSObject.Properties.Name | Where-Object {
                $_ -cnotin @('when', 'template')
            }).Count -or
                $rule.template -isnot [string] -or
                (-not $PathTemplate -and $rule.template -cnotmatch '^[A-Za-z0-9_.{}:-]+$') -or
                ($rule.template -creplace ('\{(?:' + ($fields -join '|') + ')(?::(?:title|upper))?\}'), '') -match '[{}:]') {
                throw "Invalid projectNames rule at index ${index}: $Label"
            }
            if ($PathTemplate) {
                Assert-ProjectToolsLayout $rule.template $Label
            }
            if (-not $rule.PSObject.Properties['when']) {
                if ($index -ne $Names.Count - 1) {
                    throw "Unconditional projectNames rule must be last: $Label"
                }
                continue
            }
            if ($rule.when -isnot [pscustomobject] -or -not @($rule.when.PSObject.Properties.Name).Count) {
                throw "Expected a nonempty when object: $Label"
            }
            foreach ($condition in $rule.when.PSObject.Properties) {
                $values = @($condition.Value)
                if ($condition.Name -cnotin $fields -or -not $values.Count -or
                    @($values | Where-Object {
                        $_ -isnot [string] -or [string]::IsNullOrWhiteSpace($_)
                    }).Count) {
                    throw "Invalid projectNames condition '$($condition.Name)': $Label"
                }
            }
        }
        return
    }
    if ($Names -isnot [pscustomobject] -or -not @($Names.PSObject.Properties.Name).Count) {
        throw "Expected a nonempty projectNames object: $Label"
    }
    foreach ($rule in $Names.PSObject.Properties) {
        if ($rule.Name -cnotin @('default', 'Static', 'Dynamic', 'Shared', 'Application', 'HeaderCheck', 'Dependencies', 'DotNet')) {
            throw "Unknown projectNames role '$($rule.Name)': $Label"
        }
        $template = $rule.Value
        if ($template -isnot [string] -or $template -cnotmatch '^[A-Za-z0-9_.{}-]+$' -or
            ($template -creplace '\{(?:name|kind|variant|framework)\}', '') -match '[{}]') {
            throw "Invalid projectNames template for '$($rule.Name)': $Label"
        }
    }
}

function Assert-ProjectToolsLayout($Layout, [string]$Label) {
    if ($Layout -is [array]) {
        Assert-ProjectToolsProjectNames $Layout $Label -PathTemplate
        return
    }
    if ($Layout -isnot [string] -or
        ($Layout -creplace '\{(?:name|kind|projectType|artifact|variant|framework|platform|architecture)(?::(?:title|upper))?\}', 'X') -cnotmatch '^[A-Za-z0-9_.! -]+(?:/[A-Za-z0-9_.! -]+)*/?$' -or
        @($Layout.TrimEnd('/').Split('/') | Where-Object {
            $_.Trim() -in @('', '.', '..')
        }).Count) {
        throw "Invalid layout template: $Label"
    }
}

function Get-ProjectToolsTemplateValues($Component, [string]$Variant) {
    $artifact = switch ($Variant) {
        'Shared' {
            'sharedItems'
        }
        'Dependencies' {
            'dependencies'
        }
        'HeaderCheck' {
            'headerCheck'
        }
        default {
            'project'
        }
    }
    $kind = if ($Component.kind -eq 'application') {
        'application'
    } else {
        'library'
    }
    $values = @{
        name = $Component.name
        kind = $kind
        projectType = $Component.projectType
        artifact = $artifact
        framework = $Component.msbuild.properties.TargetFramework
    }
    if ($Variant -in @('Static', 'Dynamic')) {
        $values.variant = $Variant.ToLowerInvariant()
    }
    return $values
}

function Resolve-ProjectToolsRuleTemplate($Local, $Root, [hashtable]$Values, [string]$Field) {
    foreach ($rule in @($Local) + @($Root)) {
        if (-not $rule) {
            continue
        }
        if ($rule -is [string]) {
            return $rule
        }
        $mismatches = $rule.when.PSObject.Properties | Where-Object {
            $_ -and (-not $Values[$_.Name] -or $Values[$_.Name] -cnotin @($_.Value))
        }
        if (-not $mismatches) {
            return $rule.template
        }
    }
    throw "No $Field rule for '$($Values.name)' ($($Values.artifact))."
}

function Get-ProjectToolsLayout($Model, $Component, [string]$Variant, [string]$Field) {
    $values = Get-ProjectToolsTemplateValues $Component $Variant
    $local = $Component.msbuild.$Field
    $root = $Model.Settings.$Field
    $template = Resolve-ProjectToolsRuleTemplate $local $root $values $Field
    if (-not $local -and $root -is [string] -and $Model.Settings.projectNames -isnot [array]) {
        $values.kind = $values.kind.Substring(0, 1).ToUpperInvariant() + $values.kind.Substring(1)
    }
    $path = (Expand-ProjectToolsTemplate $template $values).TrimEnd('/')
    Assert-ProjectToolsLayout $path $Field
    return $path
}

function Get-ProjectToolsOutputPath($Model, $Component, [string]$Role, [string]$Variant) {
    $scope = if ($Component.outputScope) { $Component.outputScope } else { $Model.Manifest.fileScope }
    $registryOutput = $Role -cin @('core-exportHeader', 'version-header', 'version-props', 'sourceIntegration-targets')
    if ($registryOutput) { $scope = $Model.Manifest.fileScope }
    while ($scope -and -not $scope.Outputs.ContainsKey($Role)) { $scope = $scope.Parent }
    if (-not $scope) { throw "Missing output template for '$Role' ($($Component.name))." }
    $values = @{ solutionName = $Model.Settings.solutionName; ext = Get-UdkOutputExtension $Role }
    if (-not $registryOutput) {
        if (-not $Component) { throw "Output '$Role' requires a project context." }
        foreach ($entry in (Get-ProjectToolsTemplateValues $Component $Variant).GetEnumerator()) {
            $values[$entry.Key] = $entry.Value
        }
        $values.projectDirectory = Get-ProjectToolsLayout $Model $Component $Variant 'projectDirectory'
    }
    $path = Expand-ProjectToolsTemplate $scope.Outputs[$Role] $values
    if ($path -match '[{}*?]') { throw "Invalid output path: $path" }
    $null = Resolve-ProjectToolsPath $Model.Root $path
    return $path
}

function Get-ProjectToolsNativeVariants($Component) {
    if ($Component.kind -eq 'headerOnly') { return }
    if ($Component.variants) {
        foreach ($variant in $Component.variants) {
            (Get-Culture).TextInfo.ToTitleCase($variant)
        }
    } elseif ($Component.stateScope -eq 'process') {
        'Dynamic'
    } else {
        'Static'
        'Dynamic'
    }
}

function Resolve-ProjectToolsOutputFilters($Model, $Component, $Rules) {
    foreach ($rule in $Rules) {
        $field = if ($rule.generatedPath) { 'generatedPath' } else { 'path' }
        if ($rule.$field -cnotmatch '^@output:(.+)$') {
            $rule
            continue
        }
        $role = $Matches[1]
        $variants = switch -CaseSensitive ($role) {
            'project-nativeLibrary' { Get-ProjectToolsNativeVariants $Component }
            'project-nativeApplication' { 'Application' }
            'project-headerCheck' { 'HeaderCheck' }
            'source-headerCheck' { 'HeaderCheck' }
            'shared-items' { 'Shared' }
            'dependencies-props' { 'Dependencies' }
            default { '' }
        }
        foreach ($variant in $variants) {
            $resolved = $rule.PSObject.Copy()
            $resolved.$field = Get-ProjectToolsOutputPath $Model $Component $role $variant
            $resolved
        }
    }
}

function Read-ProjectToolsModel([string]$ManifestPath) {
    $path = Resolve-UdkManifestPath $ManifestPath
    $root = Split-Path -Parent $path
    $manifest = Read-UdkManifest $path 'ComponentRegistry'
    if (($manifest.schemaVersion -isnot [int] -and $manifest.schemaVersion -isnot [long]) -or $manifest.schemaVersion -notin @(2, 3, 4, 5, 6, 7, 8)) {
        throw 'Unsupported component schemaVersion.'
    }
    $unified = $manifest.schemaVersion -ge 4
    $listField = if ($unified) {
        'components'
    } else {
        'includes'
    }
    if ($manifest.$listField -isnot [Array] -or -not $manifest.$listField.Count) {
        throw "$listField must be a nonempty array."
    }
    $manifestFields = @('schemaVersion', 'generation', $listField)
    if ($manifest.schemaVersion -in @(7, 8)) { $manifestFields += @('fileScope', 'filters') }
    if (-not $unified) {
        $manifestFields += 'msbuildApplications'
    }
    foreach ($field in $manifest.PSObject.Properties.Name) {
        if ($field -notin $manifestFields) {
            throw "Unknown manifest field: $field"
        }
    }
    $settings = $manifest.generation.msbuild
    if ($manifest.fileScope) {
        $nativeProps = @(foreach ($inputFile in $manifest.fileScope.Inputs) {
            if ($inputFile.GetAttribute('role') -ceq 'msbuild-props' -and $inputFile.GetAttribute('projectType') -ceq 'native') {
                Expand-ProjectToolsFiles $root @($inputFile.InnerText.Trim()) @()
            } elseif ($inputFile.GetAttribute('role') -cne 'version-source') {
                throw "Unsupported registry input: $($inputFile.GetAttribute('role'))"
            }
        })
        $settings | Add-Member nativeProps $nativeProps
    }
    $profile = $manifest.generation.profile
    $integration = $manifest.generation.integration
    foreach ($field in $manifest.generation.PSObject.Properties.Name) {
        if ($field -notin @('profile', 'msbuild', 'integration')) {
            throw "Unknown generation setting: $field"
        }
    }
    if (-not $profile -and $manifest.schemaVersion -eq 2) {
        $profile = 'udk'
    }
    if ($profile -and $profile -ne 'udk') {
        throw "Unknown generation profile: $profile"
    }
    if ($profile -and $integration) {
        throw 'Use either generation.profile or generation.integration.'
    }
    if ($manifest.generation -and $manifest.generation.PSObject.Properties['integration']) {
        if ($integration -isnot [pscustomobject]) {
            throw 'generation.integration must be an object.'
        }
        $integrationFields = @('sourcesTargets', 'coreExportHeader', 'versionSource', 'versionHeader', 'versionProps')
        foreach ($field in $integration.PSObject.Properties.Name) {
            if ($field -notin $integrationFields) {
                throw "Unknown integration setting: $field"
            }
        }
        foreach ($field in $integrationFields) {
            if ($integration.$field -isnot [string]) {
                throw "Expected generation.integration.$field."
            }
            $null = Resolve-ProjectToolsPath $root $integration.$field
        }
        if (-not (Test-Path -LiteralPath (Join-Path $root $integration.versionSource) -PathType Leaf)) {
            throw "Missing integration version source: $($integration.versionSource)"
        }
    }
    if (-not $settings) {
        if ($profile -ne 'udk') {
            throw 'generation.msbuild is required.'
        }
        $projectDirectory = if ($unified) {
            'Projects/MsBuild/{kind}/{name}'
        } else {
            'Projects/MsBuild/{name}'
        }
        $settings = [pscustomobject]@{ solution = 'UniversalDevKit.sln'; projectDirectory = $projectDirectory; projectName = 'UniversalDevKit.{name}.{variant}'; configurations = @('Debug', 'Release'); platforms = @('x64'); solutionFolder = 'Projects' }
    }
    foreach ($field in $settings.PSObject.Properties.Name) {
        if ($field -notin @('solution', 'solutionName', 'projectDirectory', 'projectNames', 'projectName', 'sharedProjectName', 'configurations', 'platforms', 'solutionFolder', 'props', 'nativeProps', 'targets')) {
            throw "Unknown MSBuild generation setting: $field"
        }
    }
    $null = Resolve-ProjectToolsPath $root $settings.solution
    if ($manifest.schemaVersion -ge 6) {
        Assert-ProjectToolsLayout $settings.projectDirectory 'generation.msbuild.projectDirectory'
        Assert-ProjectToolsLayout $settings.solutionFolder 'generation.msbuild.solutionFolder'
    } elseif ($settings.projectDirectory -cnotmatch '\{name\}') {
        throw 'projectDirectory must contain {name}.'
    }
    if ($settings.PSObject.Properties['projectNames']) {
        Assert-ProjectToolsProjectNames $settings.projectNames 'generation.msbuild'
        if (($settings.projectNames -isnot [array] -and -not $settings.projectNames.default) -or $settings.PSObject.Properties['projectName'] -or $settings.PSObject.Properties['sharedProjectName']) {
            throw 'Invalid root projectNames default or conflicting legacy naming fields.'
        }
    }
    foreach ($field in @('projectName', 'sharedProjectName')) {
        if ($settings.projectNames -or $manifest.fileScope) {
            break
        }
        if ($field -eq 'sharedProjectName' -and -not $settings.PSObject.Properties[$field]) {
            continue
        }
        $template = $settings.$field
        if ($template -isnot [string] -or $template -cnotmatch '^[A-Za-z0-9_.{}-]+$' -or
            $template -creplace '\{(?:name|kind|variant|framework)\}', '' -match '[{}]') {
            throw "Invalid $field template."
        }
    }
    if ($settings.PSObject.Properties['nativeProps'] -and $settings.nativeProps -isnot [array]) {
        throw 'generation.msbuild.nativeProps must be an array.'
    }
    foreach ($extensionPath in @($settings.props) + @($settings.nativeProps) + @($settings.targets)) {
        if (-not $extensionPath) {
            continue
        }
        $extension = Resolve-ProjectToolsPath $root $extensionPath
        if (-not (Test-Path -LiteralPath $extension -PathType Leaf)) {
            throw "Missing build extension: $extensionPath"
        }
    }
    foreach ($field in @('configurations', 'platforms')) {
        if ($settings.$field -isnot [Array] -or -not $settings.$field.Count) {
            throw "$field must be a nonempty array."
        }
        foreach ($value in $settings.$field) {
            if ($value -notmatch '^[A-Za-z0-9_.-]+$') {
                throw "Invalid ${field}: $value"
            }
        }
    }
    $components = [ordered]@{}
    $nativeTargets = @{}
    $applications = [ordered]@{}
    $managedLibraries = [ordered]@{}
    if ($manifest.PSObject.Properties['msbuildApplications'] -and ($profile -ne 'udk' -or $manifest.msbuildApplications -isnot [Array])) {
        throw 'msbuildApplications must be an array in the UDK profile.'
    }
    $guids = @{}
    $includes = @($manifest.$listField)
    if ($manifest.msbuildApplications) {
        $includes += $manifest.msbuildApplications
    }
    $seenIncludes = @{}
    $names = @{}
    $solutionFilters = [Collections.Generic.List[object]]::new()
    $layoutModel = [pscustomobject]@{ Root = $root; Settings = $settings; Manifest = $manifest; Integration = $integration }
    foreach ($rule in $manifest.filters) {
        $solutionFilters.Add([pscustomobject]@{ Rule = $rule; Component = $null })
    }
    $definitions = foreach ($include in $includes) {
        if ($include -isnot [string] -or $include -match '[*?]') {
            throw "Invalid component path: $include"
        }
        $componentPath = Resolve-UdkManifestPath (Resolve-ProjectToolsPath $root $include)
        if ($seenIncludes.ContainsKey($componentPath)) {
            throw "Duplicate include: $include"
        }
        $seenIncludes[$componentPath] = $true
        $definition = Read-UdkManifest $componentPath 'Component' $manifest.fileScope
        if ($definition.name -isnot [string] -or $definition.name -cnotmatch '^[A-Z][A-Za-z0-9]*(?:\.[A-Za-z0-9]+)*$' -or $names.ContainsKey($definition.name)) {
            throw "Invalid or duplicate component name: $($definition.name)"
        }
        $names[$definition.name] = $true
        if ($manifest.schemaVersion -lt 5) {
            [pscustomobject]@{ Include = $include; Component = $definition; RuntimeProjects = @() }
            continue
        }
        if (@($definition.PSObject.Properties.Name | Where-Object {
            $_ -cnotin @('name', 'projects', 'filters')
        }).Count -or
            ($null -ne $definition.projects -and $definition.projects -isnot [Array]) -or
            (-not $definition.projects.Count -and -not $definition.filters.Count)) {
            throw "Expected projects or solution filters: $include"
        }
        foreach ($rule in $definition.filters) {
            if ($rule.scope -cne 'solution') {
                throw "Component filters require scope=solution: $include"
            }
            $solutionFilters.Add([pscustomobject]@{ Rule = $rule; Component = $null })
        }
        $projectIds = @{}
        $projectTypes = @{}
        foreach ($project in $definition.projects) {
            if ($project -isnot [pscustomobject] -or $project.PSObject.Properties['name']) {
                throw "Invalid project object: $include"
            }
            $language = switch -CaseSensitive ($project.projectType) {
                { $_ -cin @('native', 'winrt') } {
                    'cpp'
                }
                {
                    $_ -cin @('classLibrary', 'wpf', 'vsix', 'winui')
                } {
                    'csharp'
                }
                default {
                    throw "Unsupported projectType in ${include}: $($project.projectType)"
                }
            }
            if ($project.PSObject.Properties['language']) {
                throw "Unknown project field 'language' in ${include}."
            }
            $project | Add-Member language $language
            $identity = "$($project.kind)/$($project.language)/$($project.projectType)"
            if ($projectTypes.ContainsKey($identity)) {
                throw "Duplicate project type $identity in $include"
            }
            $projectTypes[$identity] = $true
            if ($project.PSObject.Properties['id']) {
                if ($project.id -isnot [string] -or $project.id -cnotmatch '^[A-Za-z][A-Za-z0-9_-]*$' -or $projectIds.ContainsKey($project.id)) {
                    throw "Invalid or duplicate project id in $include"
                }
                $projectIds[$project.id] = $project
            }
        }
        $applicationCount = @($definition.projects | Where-Object kind -ceq 'application').Count
        if ($applicationCount -and $definition.projects.Count -ne 1) {
            throw "An application component must contain one project: $include"
        }
        $localTargets = [System.Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
        foreach ($project in $definition.projects) {
            if ($project.PSObject.Properties['target']) {
                if (-not $project.id -or $project.target -cnotmatch '^[A-Za-z][A-Za-z0-9_.-]*$' -or $localTargets.ContainsKey($project.target)) {
                    throw "Invalid or duplicate target in $include"
                }
                $localTargets.Add($project.target, $project.id)
                $project.PSObject.Properties.Remove('target')
            }
        }
        foreach ($project in $definition.projects) {
            $runtimeProjects = @()
            if ($project.projectType -ceq 'classLibrary' -and $project.PSObject.Properties['dependencies']) {
                if ($project.PSObject.Properties['runtimeDependencies']) {
                    throw "Use a single runtime dependency declaration in $include"
                }
                $runtimeDependencies = @(foreach ($dependency in $project.dependencies) {
                    if ($dependency.target -isnot [string] -or
                        -not $localTargets.ContainsKey($dependency.target) -or
                        $dependency.usage -cne 'runtime' -or $dependency.variant -cne 'dynamic' -or
                        @($dependency.PSObject.Properties.Name | Where-Object { $_ -cnotin @('target', 'usage', 'variant') }).Count) {
                        throw "Expected a local native dynamic runtime target in $include"
                    }
                    [pscustomobject]@{ projectId = $localTargets[$dependency.target]; variant = 'Dynamic' }
                })
                $project.PSObject.Properties.Remove('dependencies')
                $project | Add-Member runtimeDependencies $runtimeDependencies
            }
            if ($project.PSObject.Properties['runtimeDependencies']) {
                if ($project.language -cne 'csharp' -or $project.projectType -cne 'classLibrary' -or $project.runtimeDependencies -isnot [Array]) {
                    throw "runtimeDependencies requires a C# classLibrary and an array: $include"
                }
                $seenRuntimeIds = @{}
                $runtimeProjects = @(foreach ($dependency in $project.runtimeDependencies) {
                    if ($dependency -isnot [pscustomobject] -or
                        @($dependency.PSObject.Properties.Name | Where-Object {
                            $_ -cnotin @('projectId', 'variant')
                        }).Count -or
                        $dependency.projectId -isnot [string] -or $dependency.variant -cne 'Dynamic' -or
                        -not $projectIds.ContainsKey($dependency.projectId) -or $seenRuntimeIds.ContainsKey($dependency.projectId)) {
                        throw "Invalid runtime dependency in $include. Expected projectId and variant Dynamic."
                    }
                    $seenRuntimeIds[$dependency.projectId] = $true
                    $target = $projectIds[$dependency.projectId]
                    if ($target.kind -cne 'library' -or $target.language -cne 'cpp' -or $target.projectType -cne 'native' -or
                        $target.libraryType -eq 'headerOnly' -or ($target.variants -and 'Dynamic' -notin $target.variants)) {
                        throw "Runtime dependency $($dependency.projectId) must provide a native Dynamic library: $include"
                    }
                    $target
                })
                $project.PSObject.Properties.Remove('runtimeDependencies')
            }
            $projectId = $project.id
            $project.PSObject.Properties.Remove('id')
            $project | Add-Member name $definition.name
            $projectTarget = @($localTargets.Keys | Where-Object { $localTargets[$_] -ceq $projectId })
            [pscustomobject]@{ Include = $include; Component = $project; RuntimeProjects = $runtimeProjects; ProjectId = $projectId; ProjectTarget = $projectTarget }
        }
    }
    foreach ($definition in $definitions) {
        $include = $definition.Include
        $componentPath = Resolve-ProjectToolsPath $root $include
        $component = $definition.Component
        if ($component.PSObject.Properties['githubVersion']) {
            Resolve-UdkDescriptionVersion $root $component $componentPath 'githubVersion'
        }
        Resolve-UdkDescriptionAbiVersion $root $component $componentPath
        $isApplication = $component.kind -ceq 'application'
        if ($unified) {
            if ($component.language -isnot [string] -or $component.projectType -isnot [string]) {
                throw "Expected language and projectType strings: $include"
            }
        } elseif ($component.PSObject.Properties['language'] -or $component.PSObject.Properties['projectType']) {
            throw "language and projectType require schemaVersion 4: $include"
        }
        $isManagedLibrary = $manifest.schemaVersion -ge 5 -and $component.kind -ceq 'library' -and
            $component.language -ceq 'csharp' -and $component.projectType -ceq 'classLibrary'
        $isDotNet = $isManagedLibrary -or ($unified -and $isApplication -and $component.language -ceq 'csharp' -and $component.projectType -cin @('wpf', 'vsix', 'winui'))
        $isWinRT = $component.projectType -ceq 'winrt'
        if (-not $isWinRT -and $component.PSObject.Properties['projection']) { throw "projection requires projectType=winrt: $include" }
        if ($isWinRT -and ($component.kind -cne 'library' -or $component.libraryType -eq 'headerOnly' -or
            ($component.variants -and (@($component.variants).Count -ne 1 -or $component.variants[0] -cne 'Dynamic')))) {
            throw "WinRT requires a compiled Dynamic library: $include"
        }
        if ($isWinRT) {
            $component | Add-Member variants @('Dynamic') -Force
            if ($component.projection.assemblyName -cnotmatch '^[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z0-9_]+)*$' -or
                $component.projection.assemblyName -eq $component.name -or
                $component.projection.targetFramework -cnotmatch '^net[0-9]+\.[0-9]+-windows10\.0\.[0-9]+\.0$' -or
                @($component.projection.PSObject.Properties.Name | Where-Object { $_ -cnotin @('assemblyName', 'targetFramework', 'msbuildProps') }).Count) {
                throw "WinRT requires projection.assemblyName and a Windows projection.targetFramework: $include"
            }
            if ($component.projection.PSObject.Properties['msbuildProps']) {
                $propsPath = $component.projection.msbuildProps
                if ($propsPath -isnot [string] -or $propsPath -match '[*?]' -or -not $propsPath.EndsWith('.props', [StringComparison]::Ordinal) -or
                    -not (Test-Path -LiteralPath (Resolve-ProjectToolsPath $root $propsPath) -PathType Leaf)) {
                    throw "Invalid WinRT projection MSBuild props file: $include"
                }
            }
            if ($component.msbuild.properties.RootNamespace -and $component.msbuild.properties.RootNamespace -cne $component.name) {
                throw "WinRT RootNamespace must match the component name: $include"
            }
        }
        if (-not $isDotNet -and $component.name -cnotmatch '^[A-Z][A-Za-z0-9]*(?:\.[A-Za-z][A-Za-z0-9]*)*$') {
            throw "Invalid native component name: $($component.name)"
        }
        if ($unified) {
            if (-not $isDotNet -and ($component.language -cne 'cpp' -or $component.projectType -cnotin @('native', 'winrt'))) {
                throw "Unsupported language and projectType for component: $include"
            }
            if ($component.kind -ceq 'library' -and -not $isManagedLibrary) {
                $libraryType = if ($component.PSObject.Properties['libraryType']) {
                    $component.libraryType
                } else {
                    'compiled'
                }
                if ($libraryType -cnotin @('compiled', 'headerOnly')) {
                    throw "Invalid libraryType: $include"
                }
                $component.kind = $libraryType
                $component.PSObject.Properties.Remove('libraryType')
            } elseif (-not $isApplication -and -not $isManagedLibrary) {
                throw "Expected library or application kind: $include"
            }
        } elseif ($isApplication -ne ($include -in $manifest.msbuildApplications)) {
            throw "Invalid application registration: $include"
        }
        if ($isDotNet) {
            if ($component.PSObject.Properties['version']) {
                $version = $null
                if ($component.projectType -cne 'vsix' -or $component.version -isnot [string] -or
                    $component.version -cnotmatch '\A[0-9]+\.[0-9]+\.[0-9]+(?:\.[0-9]+)?\z' -or
                    -not [Version]::TryParse($component.version, [ref]$version)) {
                    throw "Expected a numeric version with three or four parts for a VSIX project: $include"
                }
            }
            foreach ($field in $component.PSObject.Properties.Name) {
                if ($field -notin @('name', 'kind', 'language', 'projectType', 'githubVersion', 'version', 'abiVersion', 'projectGuid', 'msbuild', 'buildExtensions', 'filters', 'browseFiles', 'sources', 'excludeSources', 'outputScope', 'dependencies')) {
                    throw "Unsupported C# application field: $field"
                }
            }
            foreach ($field in $component.msbuild.PSObject.Properties.Name) {
if ($field -notin @('properties', 'projectName', 'projectNames', 'projectDirectory', 'solutionFolder')) {
    throw "Unsupported C# MSBuild setting: $field"
}
            }
            $framework = $component.msbuild.properties.TargetFramework
            if ($isManagedLibrary -and ($framework -isnot [string] -or $framework -cnotmatch '^net(?:standard|coreapp)?[0-9]+(?:\.[0-9]+)*(?:-[a-z]+[0-9.]*)?$')) {
                throw "C# classLibrary requires TargetFramework in msbuild.properties: $include"
            }
            if ($component.projectType -in @('wpf', 'winui') -and ($framework -isnot [string] -or $framework -cnotmatch '^net[0-9]+\.[0-9]+-windows(?:[0-9]+(?:\.[0-9]+)*)?$')) {
                throw "WPF requires a Windows TargetFramework in msbuild.properties: $include"
            }
            if ($component.projectType -eq 'vsix' -and ($framework -isnot [string] -or $framework -cne 'net472')) {
                throw "VSIX requires TargetFramework net472 in msbuild.properties: $include"
            }
            if (-not $component.PSObject.Properties['sources']) { $component | Add-Member sources @() }
            $component.sources = @(Expand-ProjectToolsFiles $root $component.sources $component.excludeSources)
            if ($component.dependencies -and $component.projectType -ne 'winui') {
                throw "Only WinUI applications support C# component dependencies: $include"
            }
            foreach ($dependency in $component.dependencies) {
                if ($dependency.component -isnot [string] -or $dependency.visibility -cnotin @('private', 'public') -or
                    $dependency.linkage -cnotin @('same', 'dynamic') -or
                    @($dependency.PSObject.Properties.Name | Where-Object { $_ -cnotin @('component', 'visibility', 'linkage') }).Count) {
                    throw "WinUI dependencies require component, visibility and dynamic/same linkage: $include"
                }
            }
            if ($component.projectType -eq 'winui' -and $component.msbuild.properties.WindowsPackageType -and $component.msbuild.properties.WindowsPackageType -ne 'None') {
                throw "WinUI supports unpackaged applications only: $include"
            }
            $extensions = if ($component.projectType -eq 'winui') {
                @('.cs', '.xaml', '.resw', '.manifest', '.png', '.jpg', '.jpeg', '.ico', '.svg')
            } elseif ($component.projectType -eq 'wpf') {
                @('.cs', '.xaml')
            } else {
                @('.cs')
            }
            foreach ($file in $component.sources) {
                if ([IO.Path]::GetExtension($file) -notin $extensions) {
                    throw "Unsupported C# source file: $file"
                }
            }
            if ($component.projectType -eq 'wpf' -and @($component.sources | Where-Object {
                [IO.Path]::GetFileName($_) -ieq 'App.xaml'
            }).Count -gt 1) {
                throw "Expected at most one WPF App.xaml in sources: $include"
            }
        } else {
            foreach ($field in $component.PSObject.Properties.Name) {
                if ($field -notin @('name', 'githubVersion', 'abiVersion', 'projectGuid', 'headers', 'sources', 'filters', 'browseFiles', 'dependencies', 'supportedPlatforms', 'platformSources', 'stateScope', 'requirements', 'platformRequirements', 'buildExtensions', 'consumerIntegration', 'compile', 'sourceSettings', 'kind', 'language', 'projectType', 'variants', 'excludeHeaders', 'excludeSources', 'msbuild', 'outputScope', 'projection')) {
                    throw "Unknown component field: $field"
                }
            }
            if (-not $component.kind) {
                $component | Add-Member kind 'compiled'
            }
            if ($isApplication) {
                foreach ($field in $component.PSObject.Properties.Name) {
                    if ($field -notin @('name', 'kind', 'language', 'projectType', 'githubVersion', 'abiVersion', 'projectGuid', 'headers', 'sources', 'excludeHeaders', 'excludeSources', 'filters', 'browseFiles', 'requirements', 'compile', 'buildExtensions', 'msbuild', 'outputScope', 'dependencies')) {
                        throw "Unsupported application field: $field"
                    }
                }
                foreach ($field in $component.requirements.PSObject.Properties.Name) {
                    if ($field -ne 'cxxStandard') {
                        throw "Unsupported application requirement: $field"
                    }
                }
                foreach ($field in $component.compile.PSObject.Properties.Name) {
                    if ($field -ne 'includeDirectories') {
                        throw "Unsupported application compile setting: $field"
                    }
                }
                foreach ($field in $component.msbuild.PSObject.Properties.Name) {
                    if ($field -notin @('properties', 'projectName', 'projectNames', 'projectDirectory', 'solutionFolder')) {
                        throw "Unsupported application MSBuild setting: $field"
                    }
                }
            } elseif ($component.kind -notin @('compiled', 'headerOnly')) {
                throw 'Invalid library component kind.'
            }
            if (-not ($profile -or $integration) -and ($component.platformSources -or $component.platformRequirements -or $component.sourceSettings)) {
                throw 'MSBuild generation of platformSources, platformRequirements and sourceSettings requires generation.integration.'
            }
            if ($component.PSObject.Properties['variants'] -and ($component.variants -isnot [Array] -or ($component.kind -eq 'compiled' -and -not $component.variants.Count))) {
                throw 'Compiled variants must be a nonempty array.'
            }
            foreach ($field in $component.msbuild.PSObject.Properties.Name) {
                if ($field -notin @('properties', 'dynamicDefinitions', 'projectName', 'projectNames', 'projectDirectory', 'solutionFolder')) {
                    throw "Unknown component MSBuild setting: $field"
                }
            }
            foreach ($field in $component.compile.PSObject.Properties.Name) {
                if ($field -notin @('includeDirectories', 'preprocessorDefinitions', 'precompiledHeader')) {
                    throw "Unknown compile setting: $field"
                }
            }
            if ($component.requirements.cxxStandard -and $component.requirements.cxxStandard -notin @(20, 23)) {
                throw 'Supported C++ standards are 20 and 23.'
            }
            foreach ($dependency in $component.dependencies) {
                if ($isApplication) {
                    if ($dependency.target -isnot [string] -or -not $dependency.target -or
                        @($dependency.PSObject.Properties.Name | Where-Object { $_ -cnotin @('target', 'variant') }).Count -or
                        ($dependency.variant -and $dependency.variant -cnotin @('static', 'dynamic'))) {
                        throw "Expected a native target and optional static/dynamic variant: $include"
                    }
                    continue
                }
                if ($dependency.visibility -notin @('public', 'private') -or $dependency.linkage -notin @('same', 'static', 'dynamic')) {
                    throw 'Invalid dependency visibility/linkage.'
                }
            }
            foreach ($field in @('headers', 'sources')) {
                $exclude = if ($field -eq 'headers') {
                    $component.excludeHeaders
                } else {
                    $component.excludeSources
                }
                $component.$field = @(Expand-ProjectToolsFiles $root $component.$field $exclude)
            }
            foreach ($entry in $component.platformSources.PSObject.Properties) {
                $entry.Value = @(Expand-ProjectToolsFiles $root $entry.Value @())
            }
        }
        if ($component.PSObject.Properties['browseFiles']) {
            $component.browseFiles = @(Expand-ProjectToolsFiles $root $component.browseFiles @() -Ordinal | Where-Object {
                $_ -notin $component.sources -and $_ -notin $component.headers
            })
        }
        if ($component.PSObject.Properties['filters']) {
            $component.filters = @(Resolve-ProjectToolsOutputFilters $layoutModel $component $component.filters)
            foreach ($rule in $component.filters | Where-Object scope -CEQ 'solution') {
                $solutionFilters.Add([pscustomobject]@{ Rule = $rule; Component = $component })
            }
            $component.filters = @(ConvertTo-ProjectToolsFilterRules $root @($component.filters | Where-Object scope -CNE 'solution'))
        }
        if ($component.PSObject.Properties['consumerIntegration']) {
            if ($component.consumerIntegration -isnot [pscustomobject]) { throw "Invalid ConsumerIntegration: $include" }
            foreach ($backend in $component.consumerIntegration.PSObject.Properties) {
                $field, $suffix = switch -CaseSensitive ($backend.Name) {
                    'msbuild' { 'props', '.props' }
                    'cmake' { 'script', '.cmake' }
                    default { throw "Unknown ConsumerIntegration backend: $($backend.Name)" }
                }
                $file = $backend.Value.$field
                if ($backend.Value -isnot [pscustomobject] -or @($backend.Value.PSObject.Properties.Name).Count -ne 1 -or
                    $file -isnot [string] -or $file -match '[*?]' -or -not $file.EndsWith($suffix, [StringComparison]::Ordinal) -or
                    -not (Test-Path -LiteralPath (Resolve-ProjectToolsPath $root $file) -PathType Leaf)) {
                    throw "Invalid ConsumerIntegration $($backend.Name) file: $include"
                }
            }
        }
        foreach ($extensionEntry in $component.buildExtensions.PSObject.Properties) {
            if ($extensionEntry.Name -notin @('cmake', 'msbuildProps', 'msbuildTargets')) {
                throw 'Unknown build extension.'
            }
            if (($isApplication -or $isManagedLibrary) -and $extensionEntry.Name -eq 'cmake') {
                throw 'This project supports MSBuild extensions only.'
            }
            $extension = Resolve-ProjectToolsPath $root $extensionEntry.Value
            if (-not (Test-Path -LiteralPath $extension -PathType Leaf)) {
                throw "Missing build extension: $($extensionEntry.Value)"
            }
        }
        foreach ($field in @('projectDirectory', 'solutionFolder')) {
            if ($component.msbuild -and $component.msbuild.PSObject.Properties[$field]) {
                if ($manifest.schemaVersion -lt 6) {
                    throw "$field overrides require schema 6: $include"
                }
                Assert-ProjectToolsLayout $component.msbuild.$field "$include/msbuild/$field"
            }
        }
        if ($component.msbuild -and $component.msbuild.PSObject.Properties['projectNames']) {
            Assert-ProjectToolsProjectNames $component.msbuild.projectNames $include
            if (($component.msbuild.projectNames -is [array]) -ne ($settings.projectNames -is [array])) {
                throw "Use the same projectNames syntax in the component and root manifest: $include"
            }
        }
        if ($component.msbuild -and $component.msbuild.PSObject.Properties['projectName']) {
            if ($component.msbuild.projectNames -or $settings.projectNames) {
                throw "Use projectNames in $include."
            }
            $template = $component.msbuild.projectName
            if ($template -isnot [string] -or $template -cnotmatch '^[A-Za-z0-9_.{}-]+$' -or
                $template -in @('.', '..') -or ($template -creplace '\{(?:name|kind|variant|framework)\}', '') -match '[{}]' -or
                (-not $isApplication -and -not $isDotNet -and $template -cnotmatch '\{variant\}')) {
                throw "Invalid component MSBuild projectName template: $include"
            }
        }
        if (-not $component.projectGuid) {
            $identity = if ($isManagedLibrary) {
                'ClassLibrary'
            } elseif ($isApplication) {
                'Application'
            } else {
                'Shared'
            }
            $component | Add-Member projectGuid (Get-ProjectToolsGuid ('ProjectTools:' + $component.name + ':' + $identity))
        }
        $parsedGuid = [Guid]::Empty
        if (-not [Guid]::TryParse($component.projectGuid, [ref]$parsedGuid) -or $guids.ContainsKey($parsedGuid.ToString())) {
            throw 'Invalid or duplicate component GUID.'
        }
        $guids[$parsedGuid.ToString()] = $true
        if ($component.kind -eq 'headerOnly' -and ($component.sources.Count -or $component.platformSources -or $component.variants)) {
            throw 'Header-only component cannot have sources or binary variants.'
        }
        if ($isDotNet) {
            $component | Add-Member projectId $definition.ProjectId
        }
        if ($isManagedLibrary) {
            $component | Add-Member runtimeProjects $definition.RuntimeProjects
            $managedLibraries[$include] = $component
        }
        elseif ($isApplication) {
            $applications[$include] = $component
        }
        else {
            $components[$include] = $component
            foreach ($targetName in $definition.ProjectTarget) {
                if ($nativeTargets.ContainsKey($targetName)) { throw "Duplicate native target: $targetName" }
                $nativeTargets[$targetName] = $component
            }
        }
    }
    foreach ($entry in $solutionFilters) {
        if (-not $entry.Component) {
            $entry.Rule = @(Resolve-ProjectToolsOutputFilters $layoutModel $null @($entry.Rule))[0]
        }
    }
    return [pscustomobject]@{ Root = $root; Manifest = $manifest; Components = $components; NativeTargets = $nativeTargets; Applications = $applications; ManagedLibraries = $managedLibraries; Settings = $settings; Profile = $profile; Integration = $integration; SolutionFilters = $solutionFilters }
}