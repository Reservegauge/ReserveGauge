using System.Text;

namespace ReserveGauge.Windows;

// All writers and the compactor use this same, persistent lock file. Never unlink it.
public static class QuotaHistoryFile
{
    public static FileStream? TryLock(string path, int attempts = 1)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        for (var attempt = 0; attempt < attempts; attempt++)
        {
            try { return new FileStream(path + ".lock", FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None); }
            catch (IOException) when (attempt + 1 < attempts) { Thread.Sleep(20); }
            catch (IOException) { return null; }
        }
        return null;
    }

    public static void Append(string path, IEnumerable<string> lines)
    {
        using var lease = TryLock(path, 15) ?? throw new IOException("Quota history is busy.");
        using var file = new FileStream(path, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.Read);
        if (file.Length > 0)
        {
            file.Seek(-1, SeekOrigin.End);
            if (file.ReadByte() != '\n') { file.WriteByte((byte)'\n'); }
        }
        var bytes = Encoding.UTF8.GetBytes(string.Join(Environment.NewLine, lines) + Environment.NewLine);
        file.Write(bytes);
    }
}
