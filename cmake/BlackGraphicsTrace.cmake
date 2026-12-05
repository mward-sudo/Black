# Build-local checked instrumentation; pinned renderer sources stay intact.
function(black_trace_replace variable anchor replacement)
    string(REPLACE "${anchor}" "" stripped "${${variable}}")
    string(LENGTH "${${variable}}" before)
    string(LENGTH "${stripped}" after)
    string(LENGTH "${anchor}" size)
    math(EXPR count "(${before}-${after})/${size}")
    if(NOT count EQUAL 1)
        message(FATAL_ERROR "Graphics trace anchor changed: ${anchor}")
    endif()
    string(REPLACE "${anchor}" "${replacement}" edited "${${variable}}")
    set(${variable} "${edited}" PARENT_SCOPE)
endfunction()
set(trace_root "${BLACK_MAC_RUNTIME}/third_party/xemu_nv2a")
file(MAKE_DIRECTORY "${CMAKE_BINARY_DIR}/graphics-overlay")
foreach(relative IN ITEMS nv2a_glue.c hw/xbox/nv2a/pgraph/gl/surface.c hw/xbox/nv2a/pgraph/gl/shaders.c hw/xbox/nv2a/pgraph/gl/texture.c)
    file(READ "${trace_root}/${relative}" content)
    if(NOT relative STREQUAL "nv2a_glue.c")
        foreach(local_header IN ITEMS debug.h renderer.h)
            string(REPLACE "#include \"${local_header}\""
                "#include \"${trace_root}/hw/xbox/nv2a/pgraph/gl/${local_header}\"" content "${content}")
        endforeach()
    endif()
    string(PREPEND content "#include \"frame_trace.h\"\n")
    get_filename_component(name "${relative}" NAME)
    if(name STREQUAL "nv2a_glue.c")
        black_trace_replace(content "    if (scale <= 1 || !xbox_Nv2aRegPeek)"
            "    if ((scale <= 1 && !getenv(\"BLACK_STABLE_FRAMES\")) || !xbox_Nv2aRegPeek)")
        black_trace_replace(content "static void complete_flip(NV2AState *d)\n{"
            "static void complete_flip(NV2AState *d)\n{\n    uint64_t black_flip_start = black_trace_ns();\n    unsigned black_draws = s_frame_draws;")
        black_trace_replace(content "    if (!no_dl)\n        pgraph_gl_download_dirty_surfaces(d);\n    capture_hires(d);"
            "    uint64_t black_download_start = black_trace_ns();\n    if (!no_dl)\n        pgraph_gl_download_dirty_surfaces(d);\n    uint64_t black_capture_start = black_trace_ns();\n    black_trace(BLACK_TRACE_DOWNLOAD, s_flips, black_download_start, black_capture_start, no_dl, black_draws);\n    capture_hires(d);\n    uint64_t black_flip_end = black_trace_ns();\n    black_trace(BLACK_TRACE_CAPTURE, s_flips, black_capture_start, black_flip_end, 0, 0);\n    black_trace(BLACK_TRACE_FLIP, s_flips, black_flip_start, black_flip_end, black_draws, 0);")
        # The flip's end for the world timer's phase lock (display_pacing.h);
        # unlike the trace, always on.
        black_trace_replace(content "    black_trace(BLACK_TRACE_FLIP, s_flips, black_flip_start, black_flip_end, black_draws, 0);"
            "    black_trace(BLACK_TRACE_FLIP, s_flips, black_flip_start, black_flip_end, black_draws, 0);\n    black_DisplayFlip(black_DisplayNow());")
        string(PREPEND content "#include \"display_pacing.h\"\n")
    elseif(name STREQUAL "surface.c")
        # BLACK's depth/colour aliases converted on the GPU (ports/macos/overrides/xemu_surface_alias.inc).
        black_trace_replace(content "static void surface_get_dimensions(PGRAPHState *pg, unsigned int *width, unsigned int *height);\n"
            "static void surface_get_dimensions(PGRAPHState *pg, unsigned int *width, unsigned int *height);\n#include \"${CMAKE_SOURCE_DIR}/ports/macos/overrides/xemu_effect_filter.inc\"\n#include \"${CMAKE_SOURCE_DIR}/ports/macos/overrides/xemu_surface_alias.inc\"\n")
        black_trace_replace(content "        surface->height != shape->height) {\n        return false;\n    }\n\n    int surface_fmt = surface->shape.color_format;\n    int texture_fmt = shape->color_format;\n\n    if (!surface->color) {\n        // FIXME: Support zeta to color\n        return false;\n    }\n"
            "        surface->height != shape->height) {\n        return false;\n    }\n\n    int surface_fmt = surface->shape.color_format;\n    int texture_fmt = shape->color_format;\n\n    if (!surface->color) {\n        return black_alias_zeta_texture_ok(surface, shape);\n    }\n")
        black_trace_replace(content "    // FIXME: Better checks/handling on formats and surface-texture compat\n\n    int surface_fmt = surface->shape.color_format;\n    int texture_fmt = shape->color_format;\n\n    if (!surface->color) {\n        // FIXME: Support zeta to color\n        return false;\n    }\n"
            "    int surface_fmt = surface->shape.color_format;\n    int texture_fmt = shape->color_format;\n\n    if (!surface->color) {\n        return black_alias_zeta_texture_ok(surface, shape);\n    }\n")
        black_trace_replace(content "    glUseProgram(r->s2t_rndr.prog);\n    glProgramUniform1i(r->s2t_rndr.prog, r->s2t_rndr.tex_loc,\n                       texture_unit);\n    glProgramUniform2f(r->s2t_rndr.prog,\n                       r->s2t_rndr.surface_size_loc, width, height);\n"
            "    black_alias_use_program(pg, r, surface, texture_unit, width, height);\n")
        black_trace_replace(content "    glDrawArrays(GL_TRIANGLES, 0, 3);\n\n    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, gl_target, 0,\n"
            "    glDrawArrays(GL_TRIANGLES, 0, 3);\n    black_alias_after_draw(surface);\n\n    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, gl_target, 0,\n")
        black_trace_replace(content "        bool should_create = true;\n"
            "        bool should_create = true;\n        BlackSurfaceAlias black_alias = { 0, false };\n")
        black_trace_replace(content "                compare_surfaces(found, &entry);\n                pgraph_gl_surface_download_if_dirty(d, found);\n                pgraph_gl_surface_invalidate(d, found);\n"
            "                compare_surfaces(found, &entry);\n                if (!black_alias_take(d, found, &entry, color, &black_alias)) {\n                    pgraph_gl_surface_download_if_dirty(d, found);\n                    pgraph_gl_surface_invalidate(d, found);\n                }\n")
        black_trace_replace(content "            found = surface_put(d, entry.vram_addr, &entry);\n"
            "            found = surface_put(d, entry.vram_addr, &entry);\n            black_alias_finish(d, found, &black_alias);\n")
        black_trace_replace(content "                                       uint8_t *pixels)\n{\n    PGRAPHState *pg = &d->pgraph;"
            "                                       uint8_t *pixels)\n{\n    uint64_t black_read_start = black_trace_ns();\n    PGRAPHState *pg = &d->pgraph;")
        black_trace_replace(content "    bind_current_surface(d);\n}\n\nstatic void surface_download(NV2AState *d, SurfaceBinding *surface, bool force)"
            "    bind_current_surface(d);\n    black_trace(BLACK_TRACE_READBACK, 0, black_read_start, black_trace_ns(), surface->width, surface->height);\n}\n\nstatic void surface_download(NV2AState *d, SurfaceBinding *surface, bool force)")
    elseif(name STREQUAL "texture.c")
        # Anisotropic filtering setting, at least the title's own level.
        black_trace_replace(content "        glTexParameterf(binding->gl_target, GL_TEXTURE_MAX_ANISOTROPY_EXT,\n                        max_anisotropy);"
            "        glTexParameterf(binding->gl_target, GL_TEXTURE_MAX_ANISOTROPY_EXT,\n                        black_anisotropy(max_anisotropy));")
        string(PREPEND content "#include \"texture_filter.h\"\n")
        # HD texture replacement (texture_pack_gl.inc): checked once per draw,
        # tried for each texture made from guest memory, forgotten on destroy.
        black_trace_replace(content "static void texture_binding_destroy(gpointer data);\n"
            "static void texture_binding_destroy(gpointer data);\n#include \"texture_pack_gl.inc\"\n")
        black_trace_replace(content "    NV2A_GL_DGROUP_BEGIN(\"%s\", __func__);\n\n    for (i=0; i<NV2A_MAX_TEXTURES; i++) {"
            "    NV2A_GL_DGROUP_BEGIN(\"%s\", __func__);\n    black_tp_poll(d);\n\n    for (i=0; i<NV2A_MAX_TEXTURES; i++) {")
        black_trace_replace(content "            key_out->binding = generate_texture(state, texture_data, palette_data);\n"
            "            key_out->binding = generate_texture(state, texture_data, palette_data);\n            if (!surf_to_tex)\n                black_tp_created(key_out->binding, state, texture_data, length,\n                                 palette_data, is_indexed ? palette_length : 0);\n")
        black_trace_replace(content "        glDeleteTextures(1, &binding->gl_texture);\n        g_free(binding);"
            "        if (!black_tp_forget(binding))\n            glDeleteTextures(1, &binding->gl_texture);\n        g_free(binding);")
    else()
        black_trace_replace(content "void pgraph_gl_bind_shaders(PGRAPHState *pg)\n{"
            "void pgraph_gl_bind_shaders(PGRAPHState *pg)\n{\n#ifdef XBOXRECOMP_ANGLE\n    /* GLES has no GL_BGRA vertex size. The existing GLSL path must undo\n     * D3DCOLOR's BGRA byte order before both FF and programmable shaders. */\n    pg->swizzle_attrs = 0;\n    for (unsigned i = 0; i < NV2A_VERTEXSHADER_ATTRIBUTES; ++i)\n        if (pg->vertex_attributes[i].count &&\n            pg->vertex_attributes[i].format == NV097_SET_VERTEX_DATA_ARRAY_FORMAT_TYPE_UB_D3D)\n            pg->swizzle_attrs |= 1u << i;\n#endif")
        black_trace_replace(content "    GLint compiled = 0;"
            "    uint64_t black_shader_start = black_trace_ns();\n    GLint compiled = 0;")
        black_trace_replace(content "    return shader;\n}"
            "    black_trace(BLACK_TRACE_SHADER, shader, black_shader_start, black_trace_ns(), gl_shader_type, 0);\n    return shader;\n}")
    endif()
    set(dest "${CMAKE_BINARY_DIR}/graphics-overlay/${name}")
    set(previous "")
    if(EXISTS "${dest}")
        file(READ "${dest}" previous)
    endif()
    if(NOT previous STREQUAL content)
        file(WRITE "${dest}" "${content}")
    endif()
    get_target_property(sources xemu_nv2a SOURCES)
    list(REMOVE_ITEM sources "${trace_root}/${relative}")
    set_property(TARGET xemu_nv2a PROPERTY SOURCES ${sources} "${dest}")
    get_filename_component(source_dir "${trace_root}/${relative}" DIRECTORY)
    target_include_directories(xemu_nv2a PRIVATE "${source_dir}" "${CMAKE_SOURCE_DIR}/ports/macos/overrides")
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${trace_root}/${relative}")
endforeach()
# A malformed guest texture format can report PROJECT2D with dimension 0.
# The pinned sampler selector already falls back to sampler2D; keep the shader
# body consistent instead of emitting no t-register in release builds.
set(black_psh_source "${trace_root}/hw/xbox/nv2a/pgraph/glsl/psh.c")
file(READ "${black_psh_source}" black_psh)
black_trace_replace(black_psh
    "                        assert(!\"Unhandled texture dimensions\");\n                    }\n                }\n            }\n            break;\n        }\n        case PS_TEXTUREMODES_PROJECT3D:"
    "                        mstring_append_fmt(vars, \"vec4 t%d = textureProj(texSamp%d, %s(pT%d.xyw));\\n\",\n                                           i, i, tex_remap, i);\n                    }\n                }\n            }\n            break;\n        }\n        case PS_TEXTUREMODES_PROJECT3D:")
set(black_psh_overlay "${CMAKE_BINARY_DIR}/graphics-overlay/psh.c")
set(black_psh_previous "")
if(EXISTS "${black_psh_overlay}")
    file(READ "${black_psh_overlay}" black_psh_previous)
endif()
if(NOT black_psh_previous STREQUAL black_psh)
    file(WRITE "${black_psh_overlay}" "${black_psh}")
endif()
get_target_property(black_psh_sources xemu_nv2a SOURCES)
list(REMOVE_ITEM black_psh_sources "${black_psh_source}")
set_property(TARGET xemu_nv2a PROPERTY SOURCES ${black_psh_sources} "${black_psh_overlay}")
target_include_directories(xemu_nv2a PRIVATE "${trace_root}/hw/xbox/nv2a/pgraph/glsl")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${black_psh_source}")

target_link_libraries(xemu_nv2a PUBLIC black-port-ui black-texture-pack)

file(READ "${BLACK_MAC_RUNTIME}/src/video/fb_present_posix.m" presenter)
black_trace_replace(presenter "            if (s_hr_texture && now_ms() - s_hr_up_ms < 250)\n                source = s_hr_texture;"
    "            if (s_hr_texture && (getenv(\"BLACK_STABLE_FRAMES\") || now_ms() - s_hr_up_ms < 250)) {\n                source = s_hr_texture;\n                uint64_t black_source_ns = black_trace_ns();\n                black_trace(BLACK_TRACE_SOURCE, (uint32_t)s_fb_frames_presented, black_source_ns, black_source_ns, seq, xnv2a_flip_count ? xnv2a_flip_count() : 0);\n            }")
black_trace_replace(presenter "        if (build_candidates(candidates, &candidate_count) > 0) {"
    "        if (!black_StableFrameAvailable() && build_candidates(candidates, &candidate_count) > 0) {")
black_trace_replace(presenter "if (getenv(\"RECOMP_BACKGROUND\") || getenv(\"RECOMP_FLOAT\"))"
    "if (getenv(\"RECOMP_FLOAT\"))")
# The window's saved size, place and full screen (window_state.m) instead of
# RECOMP_FULLSCREEN alone.
black_trace_replace(presenter "            if (getenv(\"RECOMP_FULLSCREEN\"))\n                [s_window toggleFullScreen:nil];"
    "            black_WindowRestore(s_window);")
black_trace_replace(presenter "            [s_window orderFrontRegardless];"
    "            [s_window orderFront:nil];")
black_trace_replace(presenter "        [s_window setTitle:@\"Black - Xbox Recomp Framebuffer\"];"
    "        [s_window setTitle:getenv(\"RECOMP_BACKGROUND\") ? @\"BLACK | Scripted diagnostics (controller disabled)\" : @\"BLACK\"];")
black_trace_replace(presenter "- (void)mouseDown:(NSEvent *)event\n{"
    "- (void)mouseDown:(NSEvent *)event\n{\n    if (getenv(\"RECOMP_BACKGROUND\")) return;")
black_trace_replace(presenter "- (void)rightMouseDown:(NSEvent *)event { xbox_MousePressButton(K_MOUSE_RIGHT); }"
    "- (void)rightMouseDown:(NSEvent *)event { if (!getenv(\"RECOMP_BACKGROUND\")) xbox_MousePressButton(K_MOUSE_RIGHT); }")
black_trace_replace(presenter "- (void)otherMouseDown:(NSEvent *)event\n{"
    "- (void)otherMouseDown:(NSEvent *)event\n{\n    if (getenv(\"RECOMP_BACKGROUND\")) return;")
file(READ "${CMAKE_SOURCE_DIR}/ports/macos/overrides/presenter_input.inc" input_methods)
set(input_start "/* Shift and Ctrl are modifiers: they produce flagsChanged, not keyDown.")
string(FIND "${presenter}" "${input_start}" input_begin)
if(input_begin EQUAL -1)
    message(FATAL_ERROR "Cocoa input methods anchor changed")
endif()
string(SUBSTRING "${presenter}" ${input_begin} -1 input_suffix)
string(FIND "${input_suffix}" "\n@end" input_end)
if(input_end EQUAL -1)
    message(FATAL_ERROR "Cocoa input view end changed")
endif()
math(EXPR input_end "${input_begin} + ${input_end}")
string(SUBSTRING "${presenter}" 0 ${input_begin} input_prefix)
string(SUBSTRING "${presenter}" ${input_end} -1 input_suffix)
set(presenter "${input_prefix}${input_methods}${input_suffix}")
string(PREPEND presenter "#include \"${CMAKE_SOURCE_DIR}/ports/macos/overrides/window_state.h\"\n#include \"${CMAKE_SOURCE_DIR}/ports/macos/overrides/keyboard_mouse.h\"\n#include \"${CMAKE_SOURCE_DIR}/ports/macos/overrides/flash_menu.h\"\n")
black_trace_replace(presenter "    s_mouse_captured = on;"
    "    s_mouse_captured = on;\n    black_MouseCapture(on);")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS
    "${CMAKE_SOURCE_DIR}/ports/macos/overrides/presenter_input.inc")
# RECOMP_AA: 0 off, 1 FXAA in the scaling pass, smaa three passes before it;
# RECOMP_UPSCALE=metalfx then brings the frame to the shown size.
black_trace_replace(presenter "        int on = !(aa && strcmp(aa, \"0\") == 0);"
    "        int on = !(aa && (strcmp(aa, \"0\") == 0 || strcmp(aa, \"smaa\") == 0));")
black_trace_replace(presenter "    command = [s_queue commandBuffer];\n    encoder = [command renderCommandEncoderWithDescriptor:pass];"
    "    command = [s_queue commandBuffer];\n    source = black_PostProcess(command, source, drawable);\n    encoder = [command renderCommandEncoderWithDescriptor:pass];")
# The presenter's end-of-frame wait (fb_present_posix.m in the overrides); its
# idle sleep before a framebuffer exists stays a plain sleep.
black_trace_replace(presenter "        struct timespec delay = { .tv_sec = 0, .tv_nsec = 16666667 };\n        nanosleep(&delay, NULL);\n        frame++;"
    "        struct timespec delay = { .tv_sec = 0, .tv_nsec = 16666667 };\n        black_PresenterSleep(&delay, NULL);\n        frame++;")
# The display link's drawable (fb_present_posix.m in the overrides).
black_trace_replace(presenter "    drawable = [s_layer nextDrawable];"
    "    drawable = black_NextDrawable();")
black_trace_replace(presenter "static int update_pixels(void)\n{"
    "static int black_OriginalUpdatePixels(void)\n{")
black_trace_replace(presenter "static void render_frame(void)\n{"
    "static void black_OriginalRenderFrame(void)\n{")
black_trace_replace(presenter "    [command presentDrawable:drawable];"
    "    if (black_trace_enabled()) {\n        uint32_t black_present_id = (uint32_t)s_fb_frames_presented;\n        uint64_t black_submit_ns = black_trace_ns();\n        uint32_t black_flip_id = (uint32_t)s_hr_seq_up;\n        [drawable addPresentedHandler:^(id<MTLDrawable> shown) {\n            black_trace(BLACK_TRACE_DISPLAY, black_present_id, black_submit_ns, black_trace_ns(),\n                (uint64_t)(shown.presentedTime * 1000000000.0), black_flip_id);\n        }];\n    }\n    black_PresentDrawable(command, drawable);")
# The DAC gamma ramp (display_gamma.c) is the last step of the scaling pass,
# as the Xbox applies it to every pixel it sends to the screen.
black_trace_replace(presenter "    \"fragment float4 fs(Out in [[stage_in]], texture2d<float> tex [[texture(0)]]) {\\n\""
    "    \"static float black_ramp(texture2d<float> r, float c, int k) {\\n\"\n    \"  float x = saturate(c) * 255.0; uint i = uint(floor(x)); uint j = min(i + 1u, 255u);\\n\"\n    \"  return mix(r.read(uint2(i, 0))[k], r.read(uint2(j, 0))[k], x - float(i));\\n\"\n    \"}\\n\"\n    \"fragment float4 fs(Out in [[stage_in]], texture2d<float> tex [[texture(0)]], texture2d<float> ramp [[texture(1)]]) {\\n\"")
black_trace_replace(presenter "    \"  return float4(m, 1.0);\\n\""
    "    \"  m = float3(black_ramp(ramp, m.r, 0), black_ramp(ramp, m.g, 1), black_ramp(ramp, m.b, 2));\\n\"\n    \"  return float4(m, 1.0);\\n\"")
black_trace_replace(presenter "    [encoder setFragmentTexture:source atIndex:0];"
    "    [encoder setFragmentTexture:source atIndex:0];\n    [encoder setFragmentTexture:black_GammaTexture() atIndex:1];")
set(presenter_dest "${CMAKE_BINARY_DIR}/graphics-overlay/fb_present_posix.m")
set(previous "")
if(EXISTS "${presenter_dest}")
    file(READ "${presenter_dest}" previous)
endif()
if(NOT previous STREQUAL presenter)
    file(WRITE "${presenter_dest}" "${presenter}")
endif()
target_compile_definitions(xbox_video PRIVATE BLACK_PRESENTER_SOURCE="${presenter_dest}")
file(READ "${BLACK_MAC_GAME}/src/main_posix.c" host)
black_trace_replace(host "xbox_mmio_intercept(APU_VA, APU_VP_SIZE, apu_region_read, apu_region_write,"
    "xbox_mmio_intercept(APU_VA, getenv(\"RECOMP_REAL_DSP\") ? 0x60000u : APU_VP_SIZE, apu_region_read, apu_region_write,")
set(host_dest "${CMAKE_BINARY_DIR}/runtime-overlay/main_posix.c")
set(previous "")
if(EXISTS "${host_dest}")
    file(READ "${host_dest}" previous)
endif()
if(NOT previous STREQUAL host)
    file(WRITE "${host_dest}" "${host}")
endif()
set(BLACK_HOST_OVERLAY "${host_dest}")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS
    "${BLACK_MAC_RUNTIME}/src/video/fb_present_posix.m" "${BLACK_MAC_GAME}/src/main_posix.c")
