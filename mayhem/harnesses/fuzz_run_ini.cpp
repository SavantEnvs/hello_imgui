// Fuzz the files HelloImGui::Run reads at startup, through the public Run API with the Null
// (headless) platform/renderer backends.
//
//  - default build (fuzz_settings_ini): the input is the app's settings ini (the ";;;<<<name>>>;;;"
//    multi-part container: ImGui ini, AppWindow bounds/DPI, dockable-window visibility, misc
//    settings, SplitIds JSON, user prefs). Reaches hello_imgui_ini_settings.cpp / inicpp.h.
//  - FUZZ_CWD_INI (fuzz_cwd_ini): the input is ./hello_imgui.ini in the current folder, read for
//    [DpiAwareParams] (hello_imgui_ini_any_parent_folder.cpp); the settings ini is empty.
//
// State kept across inputs, on purpose: a private temp directory <mkdtemp> created once, and Run
// runs in <mkdtemp>/run (the cwd is switched to it only for the duration of each Run).
// hello_imgui.ini is searched from the cwd upwards and the first file that has the value wins, so
// <mkdtemp>/hello_imgui.ini holds a fixed [DpiAwareParams] value: the search always stops there,
// and no hello_imgui.ini in the fuzzer's folder, $TMPDIR or / is ever read. Every input rewrites
// all the files before Run (Run rewrites the settings ini at exit), so each result depends only on
// the input. Run creates and destroys its own ImGui context each call.
#include "hello_imgui/hello_imgui.h"
#include "imgui.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <string>
#include <unistd.h>

#include <sys/stat.h>

static std::string gOuter;  // <mkdtemp>: holds the pinned hello_imgui.ini
static std::string gDir;    // <mkdtemp>/run: the cwd during Run

static void WriteFile(const std::string& path, const uint8_t* data, size_t size)
{
    std::ofstream o(path, std::ios::binary | std::ios::trunc);
    if (size)
        o.write(reinterpret_cast<const char*>(data), (std::streamsize)size);
}

extern "C" int LLVMFuzzerInitialize(int*, char***)
{
    const char* tmp = getenv("TMPDIR");
    std::string tmpl = std::string(tmp && *tmp ? tmp : "/tmp") + "/hello_imgui_fuzz_XXXXXX";
    char* d = mkdtemp(&tmpl[0]);
    if (!d)
        abort();
    gOuter = d;
    gDir = gOuter + "/run";
    if (mkdir(gDir.c_str(), 0700) != 0)
        abort();
    return 0;
}

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size)
{
    if (gDir.empty())
        LLVMFuzzerInitialize(nullptr, nullptr);
    std::string settingsIni = gDir + "/app_settings.ini";
    // the parent-folder search stops at this file, so nothing outside <mkdtemp> is read
    static const char kPinnedIni[] = "[DpiAwareParams]\ndpiWindowSizeFactor=1\n";
    WriteFile(gOuter + "/hello_imgui.ini", reinterpret_cast<const uint8_t*>(kPinnedIni), sizeof(kPinnedIni) - 1);
#ifdef FUZZ_CWD_INI
    WriteFile(gDir + "/hello_imgui.ini", data, size);  // found first, so its values win
    WriteFile(settingsIni, nullptr, 0);
#else
    WriteFile(settingsIni, data, size);
#endif

    HelloImGui::RunnerParams p;
    p.appWindowParams.windowTitle = "fuzz";
    p.appWindowParams.restorePreviousGeometry = true;  // parse the saved [AppWindow] bounds
    p.platformBackendType = HelloImGui::PlatformBackendType::Null;
    p.rendererBackendType = HelloImGui::RendererBackendType::Null;
    p.iniFolderType = HelloImGui::IniFolderType::AbsolutePath;
    p.iniFilename = settingsIni;
    p.iniFilename_useAppWindowTitle = false;
    p.fpsIdling.enableIdling = false;
    p.imGuiWindowParams.defaultImGuiWindowType = HelloImGui::DefaultImGuiWindowType::ProvideFullScreenDockSpace;
    p.imGuiWindowParams.showStatusBar = true;
    p.imGuiWindowParams.showMenuBar = true;
    HelloImGui::DockableWindow w;
    w.label = "Logs";
    w.dockSpaceName = "MainDockSpace";
    w.rememberIsVisible = true;
    w.GuiFunction = [] { ImGui::Text("fuzz"); };
    p.dockingParams.dockableWindows.push_back(w);
    // The Null renderer does not build the font atlas from the assets folder: use ImGui's
    // embedded default font, and let ImGui manage the atlas texture.
    p.callbacks.LoadAdditionalFonts = [] {
        ImGui::GetIO().Fonts->AddFontDefault();
        ImGui::GetIO().BackendFlags |= ImGuiBackendFlags_RendererHasTextures;
    };
    int frames = 0;
    p.callbacks.ShowGui = [&frames] {
        // user prefs are a part of the settings ini; read them like an app would
        std::string pref = HelloImGui::LoadUserPref("fuzz");
        if (!pref.empty())
            ImGui::TextUnformatted(pref.c_str());
        if (++frames >= 3)
            HelloImGui::GetRunnerParams()->appShallExit = true;
    };
    // hello_imgui.ini is searched in the current folder and its parents: run from the private
    // directory, then return to the fuzzer's folder (it resolves corpus/artifact paths from there)
    char saved[4096];
    if (!getcwd(saved, sizeof(saved)) || chdir(gDir.c_str()) != 0)
        abort();
    HelloImGui::Run(p);
    if (chdir(saved) != 0)
        abort();
    return 0;
}
