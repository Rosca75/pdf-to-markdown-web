# PSScriptAnalyzer settings for deploy/ (migration plan, section 10.5):
# all default rules, excluding only PSAvoidUsingWriteHost (the scripts are interactive).
@{
    Severity     = @('Error', 'Warning', 'Information')
    ExcludeRules = @('PSAvoidUsingWriteHost')
}
