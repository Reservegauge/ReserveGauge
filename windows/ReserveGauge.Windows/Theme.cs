using System.Windows;
using System.Windows.Controls;
using System.Windows.Markup;
using Media = System.Windows.Media;

namespace ReserveGauge.Windows;

/// <summary>The Mac app's design tokens (Views/Theme.swift) and the few controls built from them.</summary>
internal static class Theme
{
    internal static readonly Media.Brush Window = Brush("F2121316");
    /// <summary>Laid over the acrylic blur: dark enough to keep text readable on a bright desktop.</summary>
    internal static readonly Media.Brush Tint = Brush("2E0B0C10");
    /// <summary>Cards and edges catch light from above, so they read as sheets of glass.</summary>
    internal static readonly Media.Brush Card = Sheen("24FFFFFF", "0CFFFFFF", "12FFFFFF");
    internal static readonly Media.Brush Stroke = Sheen("52FFFFFF", "12FFFFFF", "24FFFFFF");
    internal static readonly Media.Brush Divider = Brush("1AFFFFFF");
    internal static readonly Media.Brush Track = Brush("14FFFFFF");
    internal static readonly Media.Brush Text = Brush("F2FFFFFF");
    internal static readonly Media.Brush Secondary = Brush("C4FFFFFF");
    internal static readonly Media.Brush Tertiary = Brush("A6FFFFFF");
    internal static readonly Media.Brush Safe = Brush("4DCC8C");
    internal static readonly Media.Brush Watch = Brush("F2BF4D");
    internal static readonly Media.Brush Risky = Brush("F5804D");
    internal static readonly Media.Brush Limited = Brush("ED5966");
    internal static readonly Media.Brush Neutral = Brush("4DFFFFFF");
    internal static readonly Media.Brush Accent = Brush("739EFF");
    internal static readonly Media.FontFamily Icons = new("Segoe Fluent Icons, Segoe MDL2 Assets");

    internal static Media.SolidColorBrush Brush(string hex)
    {
        var brush = new Media.SolidColorBrush((Media.Color)Media.ColorConverter.ConvertFromString($"#{hex}")!);
        brush.Freeze();
        return brush;
    }

    private static Media.Brush Sheen(string top, string middle, string bottom)
    {
        static Media.Color Colour(string hex) => (Media.Color)Media.ColorConverter.ConvertFromString($"#{hex}")!;
        var brush = new Media.LinearGradientBrush { StartPoint = new System.Windows.Point(0, 0), EndPoint = new System.Windows.Point(0.35, 1) };
        brush.GradientStops.Add(new Media.GradientStop(Colour(top), 0));
        brush.GradientStops.Add(new Media.GradientStop(Colour(middle), 0.55));
        brush.GradientStops.Add(new Media.GradientStop(Colour(bottom), 1));
        brush.Freeze();
        return brush;
    }

    internal static Media.Brush Fade(Media.Brush brush, double opacity)
    {
        var faded = ((Media.SolidColorBrush)brush).Clone();
        faded.Opacity = opacity;
        faded.Freeze();
        return faded;
    }

    internal static TextBlock Label(string text, double size, Media.Brush colour, bool bold = false) =>
        new() { Text = text, FontSize = size, Foreground = colour, FontWeight = bold ? FontWeights.SemiBold : FontWeights.Normal, TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center };

    /// <summary>Figures in fixed-width digits, as the Mac's monoNumber, so percentages and times line up as they change.</summary>
    internal static TextBlock Number(string text, double size, Media.Brush colour, bool bold = false)
    {
        var label = Label(text, size, colour, bold);
        label.FontFamily = Numbers;
        label.TextWrapping = TextWrapping.NoWrap;
        System.Windows.Documents.Typography.SetNumeralAlignment(label, FontNumeralAlignment.Tabular);
        return label;
    }

    internal static readonly Media.FontFamily Numbers = new("Segoe UI Variable Display, Segoe UI");

    internal static TextBlock Glyph(string glyph, double size, Media.Brush colour) =>
        new() { Text = glyph, FontFamily = Icons, FontSize = size, Foreground = colour, VerticalAlignment = VerticalAlignment.Center };

    internal static Border CardOf(UIElement child) =>
        new() { Background = Card, BorderBrush = Stroke, BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(12), Padding = new Thickness(14, 12, 14, 12), Margin = new Thickness(0, 0, 0, 12), Child = child };

    internal static System.Windows.Controls.Button IconButton(string glyph, string name, Action action)
    {
        var button = new System.Windows.Controls.Button { Content = glyph, FontFamily = Icons, FontSize = 12, Width = 30, Height = 30, Margin = new Thickness(8, 0, 0, 0), ToolTip = name, Style = (Style)Resources["Chip"] };
        System.Windows.Automation.AutomationProperties.SetName(button, name);
        button.Click += (_, _) => action();
        return button;
    }

    /// <summary>Text that acts when clicked, like the Mac's plain buttons: no chip, brighter on hover.</summary>
    internal static System.Windows.Controls.Button PlainButton(string label, Action action)
    {
        var button = new System.Windows.Controls.Button { Content = label, FontSize = 11, Padding = new Thickness(4, 4, 4, 4), Margin = new Thickness(10, 0, 0, 0), Style = (Style)Resources["Plain"] };
        button.Click += (_, _) => action();
        return button;
    }

    internal static System.Windows.Controls.Button TextButton(string label, Action action)
    {
        var button = new System.Windows.Controls.Button { Content = label, FontSize = 11, Padding = new Thickness(10, 4, 10, 4), Margin = new Thickness(10, 0, 0, 0), Style = (Style)Resources["Chip"] };
        button.Click += (_, _) => action();
        return button;
    }

    internal static System.Windows.Controls.CheckBox Check(string label, string name, bool value, Action<bool> changed)
    {
        var box = new System.Windows.Controls.CheckBox { Content = label.Length == 0 ? null : label, IsChecked = value, Style = (Style)Resources["Tick"] };
        System.Windows.Automation.AutomationProperties.SetName(box, name);
        // Checked and Unchecked, not Click, so a screen reader or other UI Automation toggle saves too.
        box.Checked += (_, _) => changed(true);
        box.Unchecked += (_, _) => changed(false);
        return box;
    }

    internal static System.Windows.Controls.RadioButton Segment(string label, string group, bool selected, Action chosen)
    {
        var radio = new System.Windows.Controls.RadioButton { Content = label, GroupName = group, IsChecked = selected, Style = (Style)Resources["Segment"] };
        radio.Click += (_, _) => chosen();
        return radio;
    }

    internal static readonly ResourceDictionary Resources = (ResourceDictionary)XamlReader.Parse("""
        <ResourceDictionary xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml">
          <Style x:Key="Chip" TargetType="Button">
            <Setter Property="Foreground" Value="#9EFFFFFF"/>
            <Setter Property="Background" Value="#14FFFFFF"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
              <Setter.Value>
                <ControlTemplate TargetType="Button">
                  <Border x:Name="b" Background="{TemplateBinding Background}" BorderBrush="#24FFFFFF" BorderThickness="1" CornerRadius="8" Padding="{TemplateBinding Padding}">
                    <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                  </Border>
                  <ControlTemplate.Triggers>
                    <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Background" Value="#26FFFFFF"/><Setter Property="Foreground" Value="#F2FFFFFF"/></Trigger>
                    <Trigger Property="IsPressed" Value="True"><Setter TargetName="b" Property="Opacity" Value="0.75"/></Trigger>
                    <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="b" Property="BorderBrush" Value="#739EFF"/></Trigger>
                  </ControlTemplate.Triggers>
                </ControlTemplate>
              </Setter.Value>
            </Setter>
          </Style>
          <Style x:Key="Plain" TargetType="Button">
            <Setter Property="Foreground" Value="#C4FFFFFF"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
              <Setter.Value>
                <ControlTemplate TargetType="Button">
                  <Border x:Name="b" Background="Transparent" BorderBrush="Transparent" BorderThickness="1" CornerRadius="6" Padding="{TemplateBinding Padding}">
                    <ContentPresenter x:Name="c" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                  </Border>
                  <ControlTemplate.Triggers>
                    <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="c" Property="Opacity" Value="0.8"/></Trigger>
                    <Trigger Property="IsPressed" Value="True"><Setter TargetName="c" Property="Opacity" Value="0.6"/></Trigger>
                    <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="b" Property="BorderBrush" Value="#739EFF"/></Trigger>
                    <Trigger Property="IsEnabled" Value="False"><Setter Property="Cursor" Value="Arrow"/></Trigger>
                  </ControlTemplate.Triggers>
                </ControlTemplate>
              </Setter.Value>
            </Setter>
          </Style>
          <Style x:Key="Tick" TargetType="CheckBox">
            <Setter Property="Foreground" Value="#F2FFFFFF"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="MinHeight" Value="26"/>
            <Setter Property="Template">
              <Setter.Value>
                <ControlTemplate TargetType="CheckBox">
                  <StackPanel Orientation="Horizontal" Background="Transparent" VerticalAlignment="Center">
                    <Border x:Name="box" Width="17" Height="17" CornerRadius="5" Background="#24FFFFFF" BorderBrush="#1AFFFFFF" BorderThickness="1" VerticalAlignment="Center">
                      <Path x:Name="tick" Data="M 3,8 L 6.5,11.5 L 12,4.5" Stroke="White" StrokeThickness="2" Visibility="Collapsed"/>
                    </Border>
                    <ContentPresenter x:Name="text" Margin="8,0,0,0" VerticalAlignment="Center"/>
                  </StackPanel>
                  <ControlTemplate.Triggers>
                    <Trigger Property="IsChecked" Value="True"><Setter TargetName="box" Property="Background" Value="#739EFF"/><Setter TargetName="tick" Property="Visibility" Value="Visible"/></Trigger>
                    <Trigger Property="HasContent" Value="False"><Setter TargetName="text" Property="Margin" Value="0"/></Trigger>
                    <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="box" Property="BorderBrush" Value="White"/></Trigger>
                  </ControlTemplate.Triggers>
                </ControlTemplate>
              </Setter.Value>
            </Setter>
          </Style>
          <Style x:Key="Segment" TargetType="RadioButton">
            <Setter Property="Foreground" Value="#9EFFFFFF"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
              <Setter.Value>
                <ControlTemplate TargetType="RadioButton">
                  <Border x:Name="b" CornerRadius="6" Padding="12,5" Background="#0FFFFFFF" BorderBrush="Transparent" BorderThickness="1" Margin="0,0,4,0">
                    <ContentPresenter HorizontalAlignment="Center"/>
                  </Border>
                  <ControlTemplate.Triggers>
                    <Trigger Property="IsChecked" Value="True"><Setter TargetName="b" Property="Background" Value="#4D739EFF"/><Setter TargetName="b" Property="BorderBrush" Value="#80739EFF"/><Setter Property="Foreground" Value="#F2FFFFFF"/></Trigger>
                    <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="b" Property="BorderBrush" Value="White"/></Trigger>
                  </ControlTemplate.Triggers>
                </ControlTemplate>
              </Setter.Value>
            </Setter>
          </Style>
          <Style TargetType="ScrollBar">
            <Setter Property="Width" Value="6"/>
            <Setter Property="MinWidth" Value="6"/>
            <Setter Property="Template">
              <Setter.Value>
                <ControlTemplate TargetType="ScrollBar">
                  <Track x:Name="PART_Track" IsDirectionReversed="True">
                    <Track.Thumb>
                      <Thumb>
                        <Thumb.Template><ControlTemplate TargetType="Thumb"><Border Background="#33FFFFFF" CornerRadius="3"/></ControlTemplate></Thumb.Template>
                      </Thumb>
                    </Track.Thumb>
                  </Track>
                </ControlTemplate>
              </Setter.Value>
            </Setter>
          </Style>
        </ResourceDictionary>
        """);
}
