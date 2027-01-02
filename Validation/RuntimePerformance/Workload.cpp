// Same fixed workload for both engines. No WinLift APIs or per-engine code.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <d3d9.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cwchar>
#include <cstdlib>
#include <vector>

using Clock = std::chrono::steady_clock;
static void require(bool ok, const char *stage) {
    if (!ok) { std::fprintf(stderr, "Failure at %s\n", stage); std::exit(1); }
}
static double elapsed(Clock::time_point start) {
    return std::chrono::duration<double, std::milli>(Clock::now() - start).count();
}
template<class Body> static void measure(const char *label, int count, Body body) {
    std::vector<double> ms;
    for (int frame = -3; frame < count; ++frame) {
        auto start = Clock::now();
        body(frame+3);
        if (frame >= 0) ms.push_back(elapsed(start));
    }
    std::sort(ms.begin(), ms.end());
    std::printf("%s median_ms=%.4f p95_ms=%.4f worst_ms=%.4f\n",
                label, ms[count/2], ms[(95*count-1)/100], ms.back());
}
struct Channel { HANDLE request, response; };
static DWORD WINAPI worker(void *arg) {
    auto channel = static_cast<Channel *>(arg);
    for (int i = 0; i < 34 * 128; ++i) {
        require(WaitForSingleObject(channel->request,5000)==WAIT_OBJECT_0, "worker wait");
        require(SetEvent(channel->response), "worker signal");
    }
    return 0;
}
static void thread_handoff() {
    Channel channel{CreateEventW(nullptr,FALSE,FALSE,nullptr), CreateEventW(nullptr,FALSE,FALSE,nullptr)};
    HANDLE thread = CreateThread(nullptr,0,worker,&channel,0,nullptr);
    require(thread && channel.request && channel.response, "start worker");
    measure("threads",31,[&](int) {
        for (int i=0; i<128; ++i) {
            require(SetEvent(channel.request), "signal");
            require(WaitForSingleObject(channel.response,5000)==WAIT_OBJECT_0, "response");
        }
    });
    require(WaitForSingleObject(thread,5000)==WAIT_OBJECT_0, "join");
    CloseHandle(thread); CloseHandle(channel.request); CloseHandle(channel.response);
}
static void simulate() {
    struct Motion { unsigned pos, velocity; };
    std::vector<Motion> units(32768);
    for (unsigned i=0; i<units.size(); ++i) units[i]={397*i, 17*i+101};
    measure("simulation",61,[&](int frame) {
        for (int step=0; step<48; ++step) {
            for (auto &u : units) {
                u.velocity += ((u.pos>>6) ^ (u.pos<<3)) + frame;
                u.pos += u.velocity;
                if (u.pos>0xe0000000U) u.velocity = 0U - u.velocity;
            }
        }
    });
    unsigned value=0;
    for (auto u : units) value += u.pos;
    std::printf("Simulation result %u\n", value);
}
static void text_and_scroll(int scale) {
    HDC dc=CreateCompatibleDC(nullptr);
    BITMAPINFO info{};
    info.bmiHeader.biSize=sizeof(BITMAPINFOHEADER);
    const int w=780*scale, h=520*scale;
    info.bmiHeader.biWidth=w; info.bmiHeader.biHeight=-h;
    info.bmiHeader.biBitCount=32; info.bmiHeader.biPlanes=1;
    void *data=nullptr;
    HBITMAP dib=CreateDIBSection(dc,&info,DIB_RGB_COLORS,&data,nullptr,0);
    require(dc && dib && data,"DIB");
    HGDIOBJ old=SelectObject(dc,dib);
    const wchar_t *families[]={L"Segoe UI",L"Arial",L"Calibri",L"SimSun",L"Microsoft YaHei UI",L"Consolas"};
    const auto baseFont=GetCurrentObject(dc,OBJ_FONT);
    HFONT fonts[6]{};
    for (int i=0; i<6; ++i) {
        fonts[i]=CreateFontW(-15*scale,0,0,0,FW_NORMAL,0,0,0,DEFAULT_CHARSET,0,0,ANTIALIASED_QUALITY,0,families[i]);
        require(fonts[i],"font");
    }
    measure(scale==2?"document192":"document96",121,[&](int frame) {
        require(PatBlt(dc,0,0,w,h,WHITENESS),"fill");
        for (int line=0; line<20; ++line) {
            wchar_t text[96];
            int length=std::swprintf(text,96,L"%05d    Frame time    帧时间与渲染设置    ABC    顯示設定",line+frame);
            SelectObject(dc,fonts[(line+frame)%6]);
            require(TextOutW(dc,12*scale,scale*(line*25+6),text,length),"TextOut");
        }
        GdiFlush();
    });
    SelectObject(dc,baseFont);
    for (auto font: fonts) DeleteObject(font);
    SelectObject(dc,old); DeleteObject(dib); DeleteDC(dc);
}
static void draws() {
    const DWORD style=WS_OVERLAPPEDWINDOW;
    RECT r{0,0,960,540}; AdjustWindowRect(&r,style,FALSE);
    HWND window=CreateWindowExW(0,L"STATIC",L"WinLift rendering workload",style,
        CW_USEDEFAULT,CW_USEDEFAULT,r.right-r.left,r.bottom-r.top,nullptr,nullptr,GetModuleHandleW(nullptr),nullptr);
    require(window,"window"); ShowWindow(window,SW_SHOWNOACTIVATE);
    IDirect3D9 *api=Direct3DCreate9(D3D_SDK_VERSION);
    require(api,"D3D9");
    D3DPRESENT_PARAMETERS pp{};
    pp.Windowed=TRUE; pp.hDeviceWindow=window; pp.SwapEffect=D3DSWAPEFFECT_DISCARD;
    pp.BackBufferFormat=D3DFMT_X8R8G8B8; pp.PresentationInterval=D3DPRESENT_INTERVAL_IMMEDIATE;
    IDirect3DDevice9 *gpu=nullptr;
    require(SUCCEEDED(api->CreateDevice(0,D3DDEVTYPE_HAL,window,D3DCREATE_HARDWARE_VERTEXPROCESSING,&pp,&gpu)),"hardware D3D9");
    struct Vertex { float x,y,z,w; DWORD color; };
    gpu->SetRenderState(D3DRS_LIGHTING,FALSE);
    gpu->SetRenderState(D3DRS_CULLMODE,D3DCULL_NONE);
    gpu->SetFVF(D3DFVF_XYZRHW|D3DFVF_DIFFUSE);
    measure("draws9",121,[&](int frame) {
        MSG message;
        while (PeekMessageW(&message,nullptr,0,0,PM_REMOVE)) DispatchMessageW(&message);
        require(SUCCEEDED(gpu->Clear(0,nullptr,D3DCLEAR_TARGET,0xff10202b,1.f,0)),"clear");
        require(SUCCEEDED(gpu->BeginScene()),"begin");
        for (int i=0; i<512; ++i) {
            float x=(i%32)*30.f, y=(i/32)*32.f+6.f*std::sin((i+frame)*.1f);
            Vertex v[]={{x,y,0,1,0xff18bdee},{x+24,y+6,0,1,0xff7e56dd},{x+10,y+23,0,1,0xfff0fafc}};
            require(SUCCEEDED(gpu->DrawPrimitiveUP(D3DPT_TRIANGLELIST,1,v,sizeof(Vertex))),"draw");
        }
        require(SUCCEEDED(gpu->EndScene()),"end");
        require(SUCCEEDED(gpu->Present(nullptr,nullptr,nullptr,nullptr)),"present");
    });
    gpu->Release(); api->Release(); DestroyWindow(window);
}
int main(int argc, char **) {
    std::setvbuf(stdout,nullptr,_IONBF,0);
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    std::printf("bits=%zu dpi=%u\n",sizeof(void*)*8,GetDpiForSystem());
    simulate(); thread_handoff();
    text_and_scroll(1); text_and_scroll(2);
    if (argc==1) draws();
    return 0;
}
