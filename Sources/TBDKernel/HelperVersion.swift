/// The version of the TBD Server helper bundle this build expects. The helper
/// is installed once per version at `$TBD_HOME/helper/<version>/` and never
/// rebuilt in place; bump this when the helper's contents must change.
public enum HelperVersion {
    public static let current: Int = 1
}
