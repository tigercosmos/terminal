//
//  PaneGLShaders.swift
//  TerminalLinux
//

import CGtk

/// The pane's GL program: the macOS Metal shader, ported to GLSL.
///
/// One source serves desktop GL and GLES. GTK 4.6 hands back a 3.2 core
/// context even when 3.3 is asked for, so the desktop dialect is GLSL 1.50:
/// no `layout(location)`, so attribute slots are bound by name before linking
/// (`Attribute`). GLES 3.0 reads the same body under `#version 300 es`.
enum PaneGLShaders {
    /// Attribute slots, bound before linking. One per `CellInstance` field
    /// the shader reads; `padding` has none.
    enum Attribute: GLuint, CaseIterable {
        case origin = 0
        case size
        case color
        case uvOrigin
        case uvSize
        case kind

        var name: String {
            switch self {
            case .origin: "instanceOrigin"
            case .size: "instanceSize"
            case .color: "instanceColor"
            case .uvOrigin: "instanceUVOrigin"
            case .uvSize: "instanceUVSize"
            case .kind: "instanceKind"
            }
        }
    }

    /// The first lines of both stages for the current context's dialect.
    ///
    /// `highp` on GLES because a mediump float has 10 bits of mantissa: not
    /// enough to address a single texel of a 2048-texel atlas.
    static func header(isES: Bool) -> String {
        isES
            ? "#version 300 es\nprecision highp float;\nprecision highp int;\n"
            : "#version 150\n"
    }

    static let vertexSource = """
        in vec2 instanceOrigin;
        in vec2 instanceSize;
        in vec4 instanceColor;
        in vec2 instanceUVOrigin;
        in vec2 instanceUVSize;
        in uint instanceKind;

        // The view's size in points, and the whole-grid shift in points with
        // y down. Smooth scrolling lives in `translation` so a sub-row offset
        // never invalidates an instance.
        uniform vec2 viewport;
        uniform vec2 translation;

        out vec4 color;
        out vec2 uv;
        flat out uint kind;

        // Quad corners come from gl_VertexID, so only the instance array is
        // uploaded: two triangles, the same order as the Metal shader.
        const vec2 corners[6] = vec2[6](
            vec2(0.0, 0.0), vec2(1.0, 0.0), vec2(0.0, 1.0),
            vec2(0.0, 1.0), vec2(1.0, 0.0), vec2(1.0, 1.0)
        );

        void main() {
            vec2 corner = corners[gl_VertexID];
            vec2 point = instanceOrigin + corner * instanceSize + translation;

            // Points, y down from the top-left, into clip space. GL's window
            // origin is bottom-left, as Metal's clip space is y up, so the
            // flip is the same one the Metal shader makes.
            vec2 normalized = point / viewport;
            gl_Position = vec4(normalized.x * 2.0 - 1.0, 1.0 - normalized.y * 2.0, 0.0, 1.0);
            color = instanceColor;
            uv = instanceUVOrigin + corner * instanceUVSize;
            kind = instanceKind;
        }
        """

    static let fragmentSource = """
        in vec4 color;
        in vec2 uv;
        flat in uint kind;

        uniform sampler2D atlas;

        out vec4 fragColor;

        void main() {
            if (kind == 0u) {
                fragColor = color;
                return;
            }
            if (kind == 3u) {
                // A Kitty image: its own texture is bound in the atlas's
                // place, uploaded as straight-alpha RGBA, so it is drawn as
                // sampled — the Metal shader's `return sample`.
                fragColor = texture(atlas, uv);
                return;
            }
            // The atlas's bytes are BGRA, uploaded as RGBA so the same path
            // works on GLES, which has no BGRA upload format; swizzling here
            // puts the channels back.
            vec4 texel = texture(atlas, uv).bgra;
            if (kind == 2u) {
                // Cairo stores premultiplied pixels. The blend is
                // straight-alpha, so undo the multiplication here.
                fragColor = texel.a > 0.0 ? vec4(texel.rgb / texel.a, texel.a) : vec4(0.0);
                return;
            }
            // Monochrome glyphs use the texture alpha as coverage; their RGB
            // is deliberately ignored so the cell owns the foreground.
            fragColor = vec4(color.rgb, color.a * texel.a);
        }
        """

    /// Compiles and links the program, or throws with the driver's log.
    static func makeProgram(isES: Bool) throws -> GLuint {
        let header = header(isES: isES)
        let vertexShader = try compile(GLenum(GL_VERTEX_SHADER), header + vertexSource, stage: "vertex")
        let fragmentShader: GLuint
        do {
            fragmentShader = try compile(
                GLenum(GL_FRAGMENT_SHADER), header + fragmentSource, stage: "fragment"
            )
        } catch {
            epoxy_glDeleteShader!(vertexShader)
            throw error
        }

        let program = epoxy_glCreateProgram!()
        epoxy_glAttachShader!(program, vertexShader)
        epoxy_glAttachShader!(program, fragmentShader)
        for attribute in Attribute.allCases {
            epoxy_glBindAttribLocation!(program, attribute.rawValue, attribute.name)
        }
        // GLES has no explicit output binding; its single output is slot 0.
        if !isES {
            epoxy_glBindFragDataLocation!(program, 0, "fragColor")
        }
        epoxy_glLinkProgram!(program)
        // Flagged for deletion now, freed with the program.
        epoxy_glDeleteShader!(vertexShader)
        epoxy_glDeleteShader!(fragmentShader)

        var linked: GLint = 0
        epoxy_glGetProgramiv!(program, GLenum(GL_LINK_STATUS), &linked)
        guard linked != 0 else {
            let log = infoLog(program, length: epoxy_glGetProgramiv!, read: epoxy_glGetProgramInfoLog!)
            epoxy_glDeleteProgram!(program)
            throw PaneGLRendererError.programLink(log: log)
        }
        return program
    }

    private static func compile(
        _ kind: GLenum, _ source: String, stage: String
    ) throws -> GLuint {
        let shader = epoxy_glCreateShader!(kind)
        source.withCString { pointer in
            var sources: [UnsafePointer<GLchar>?] = [pointer]
            epoxy_glShaderSource!(shader, 1, &sources, nil)
        }
        epoxy_glCompileShader!(shader)
        var compiled: GLint = 0
        epoxy_glGetShaderiv!(shader, GLenum(GL_COMPILE_STATUS), &compiled)
        guard compiled != 0 else {
            let log = infoLog(shader, length: epoxy_glGetShaderiv!, read: epoxy_glGetShaderInfoLog!)
            epoxy_glDeleteShader!(shader)
            throw PaneGLRendererError.shaderCompilation(stage: stage, log: log)
        }
        return shader
    }

    /// The whole info log, however long the driver made it.
    private static func infoLog(
        _ object: GLuint,
        length query: @convention(c) (GLuint, GLenum, UnsafeMutablePointer<GLint>?) -> Void,
        read: @convention(c) (GLuint, GLsizei, UnsafeMutablePointer<GLsizei>?, UnsafeMutablePointer<GLchar>?) -> Void
    ) -> String {
        var length: GLint = 0
        query(object, GLenum(GL_INFO_LOG_LENGTH), &length)
        guard length > 1 else { return "(empty log)" }
        var buffer = [GLchar](repeating: 0, count: Int(length))
        read(object, length, nil, &buffer)
        return String(cString: buffer)
    }
}
