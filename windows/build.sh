#!/bin/bash
# Builds Qatra.exe with Mono's compiler (sudo apt install mono-devel)
cd "$(dirname "$0")/src"
mkdir -p ../out
mcs -langversion:7.2 -target:winexe -platform:x64 -optimize+ -sdk:4.8-api -out:../out/Qatra.exe -win32res:qatra.res \
  -r:Microsoft.Web.WebView2.Core.dll -r:Microsoft.Web.WebView2.WinForms.dll \
  -r:System.Windows.Forms -r:System.Drawing -r:System.Net.Http -r:System.Web.Extensions -r:System.IO.Compression -r:System.IO.Compression.FileSystem \
  -res:ui.html,ui.html -res:qatra.ico,qatra.ico -res:Microsoft.Web.WebView2.Core.dll,Microsoft.Web.WebView2.Core.dll \
  -res:Microsoft.Web.WebView2.WinForms.dll,Microsoft.Web.WebView2.WinForms.dll -res:WebView2Loader.dll,WebView2Loader.dll Engine.cs Toolbox.cs App.cs
