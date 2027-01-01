using System.Collections.Frozen;

namespace DBSyncTool.Models
{
    /// <summary>
    /// The tables that hold the IDs of tables, fields, indexes, classes and enums. They belong together:
    /// copying only some of them leaves AxDB with IDs from two environments. The list is fixed
    /// for that reason and is switched on or off as a whole.
    /// </summary>
    public static class MetadataTables
    {
        /// <summary>The table that stands for the whole list in Tables to Copy, --tables and --failed-from.</summary>
        public const string Dictionary = "SQLDICTIONARY";

        public static IReadOnlyList<string> Names { get; } =
        [
            "CLASSIDTABLE",
            "CONFIGKEYIDTABLE",
            "ENUMIDTABLE",
            "ENUMVALUETABLE",
            "GLOBALFIELDIDPOOL",
            "LICENSECODEIDTABLE",
            Dictionary,
            "SYSANCESTORSTABLE",
            "SYSTABLEIDTABLE",
            "TABLEFIELDIDTABLE",
            "TABLEFULLTEXTIDTABLE",
            "TABLEIDTABLE",
            "TABLEINDEXIDTABLE",
            "TABLEMETADATATABLE",
            "TYPEIDTABLE",
        ];

        private static readonly FrozenSet<string> NameSet = Names.ToFrozenSet(StringComparer.OrdinalIgnoreCase);

        public static bool Contains(string tableName) => NameSet.Contains(tableName);
    }
}
