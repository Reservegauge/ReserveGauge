using System.Diagnostics;

namespace ReserveGauge.Windows;

public static class CliLaunch
{
    public static ProcessStartInfo Create(string file, params string[] arguments)
    {
        if (!file.EndsWith(".cmd", StringComparison.OrdinalIgnoreCase))
        {
            var executable = new ProcessStartInfo(file);
            foreach (var argument in arguments) { executable.ArgumentList.Add(argument); }
            return executable;
        }

        // npm installs a batch shim, which CreateProcess cannot launch directly.
        // Every argument here comes from our code. Refuse shell expansions in the
        // resolved path and arguments rather than passing them through to cmd.exe.
        return new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "cmd.exe")) {
            Arguments = "/d /v:off /s /c \"" + string.Join(" ", new[] { Path.GetFullPath(file) }.Concat(arguments).Select(Quote)) + "\""
        };
    }

    private static string Quote(string value)
    {
        if (value.IndexOfAny(['%', '!', '^', '&', '|', '<', '>', '"', '\r', '\n']) >= 0)
        {
            throw new InvalidOperationException("The CLI launcher path is not supported.");
        }
        return "\"" + value + "\"";
    }
}
