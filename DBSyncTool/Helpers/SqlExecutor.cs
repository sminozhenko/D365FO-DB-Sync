using Microsoft.Data.SqlClient;

namespace DBSyncTool.Helpers
{
    /// <summary>Runs a statement that returns no rows, so that Stop can interrupt it.</summary>
    public static class SqlExecutor
    {
        public static async Task ExecuteNonQueryAsync(string sql, SqlConnection connection, SqlTransaction? transaction,
            int timeoutSeconds, CancellationToken cancellationToken)
        {
            using var command = new SqlCommand(sql, connection, transaction) { CommandTimeout = timeoutSeconds };

            // Register the token to physically abort the in-flight command (e.g. a DDL ALTER
            // blocked on a schema lock) so Stop can interrupt it and the worker can exit.
            using (cancellationToken.Register(() => { try { command.Cancel(); } catch { /* best-effort */ } }))
            {
                await command.ExecuteNonQueryAsync(cancellationToken);
            }
        }
    }
}
