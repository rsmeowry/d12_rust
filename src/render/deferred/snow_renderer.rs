use crate::app::RenderOpts;
use crate::render::deferred::post::Blitter;
use crate::render::deferred::GBuffer;
use crate::render::graph::pass::ResLoad;
use crate::render::graph::res::{ResId, ResSize};
use crate::render::graph::FrameGraph;
use crate::render::pipeline::desc::{Depth, PipelineDesc};
use crate::render::pipeline::PipelineId;
use crate::render::renderer::{Renderer, GB_ALBEDO, GB_MATERIAL, GB_NORMALS, SCENE_FORMAT};
use crate::render::texture::{MipCount, Texture};
use glam::{Mat4, Vec3, Vec4};
use windows::Win32::Graphics::Direct3D::D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST;
use windows::Win32::Graphics::Direct3D12::{D3D12_COMPARISON_FUNC_GREATER_EQUAL, D3D12_CULL_MODE_FRONT, D3D12_CULL_MODE_NONE};
use crate::render::builtin::Vertex3;
use crate::render::mesh::Mesh;
use crate::render::shadows::SHADOW_EXTEND;
use crate::render::vertex::Vertex;
use crate::wrappers::graphics::GraphicsDevice;

#[derive(Debug)]
pub struct SnowPass {
    snow: PipelineId,
    depth_writer: PipelineId,

    snow_detail: Texture,
    snow_noise: Texture,
    snow_noise_normals: Texture,
    regular_snow_albedo: Texture,
    regular_snow_normals: Texture,
    thin_snow_albedo: Texture,
    thin_snow_normals: Texture,

    snow_glitter: Texture,
    snow_glitter_normals: Texture,

    depth_proj: ResId,
    target_tex: ResId,
    target_normals: ResId,
    target_materials: ResId,
}

impl SnowPass {
    pub fn new(rd: &mut Renderer) -> anyhow::Result<Self> {
        let mut batch = rd.gd.begin_upload()?;

        let snow_detail = Texture::load(&mut batch, &std::fs::read("assets/textures/snow/snow_detail.png")?, false, MipCount::All, "SnowDetail")?;
        let snow_noise = Texture::load(&mut batch, &std::fs::read("assets/textures/snow/snow_noise.png")?, false, MipCount::All, "SnowNoise")?;
        let snow_noise_normals = Texture::load(&mut batch, &std::fs::read("assets/textures/snow/snow_noise_normal.png")?, false, MipCount::All, "SnowNoiseNormals")?;
        let regular_snow_albedo = Texture::load(&mut batch, &std::fs::read("assets/textures/snow/snow_albedo.png")?, true, MipCount::All, "SnowAlbedo")?;
        let regular_snow_normals = Texture::load(&mut batch, &std::fs::read("assets/textures/snow/snow_normal.png")?, false, MipCount::All, "SnowNormals")?;
        let thin_snow_albedo = Texture::load(&mut batch, &std::fs::read("assets/textures/snow/snow_thin_albedo.png")?, true, MipCount::All, "ThinSnowAlbedo")?;
        let thin_snow_normals = Texture::load(&mut batch, &std::fs::read("assets/textures/snow/snow_thin_normals.png")?, false, MipCount::All, "ThinSnowNormals")?;
        let snow_glitter = Texture::load(&mut batch, &std::fs::read("assets/textures/snow/snow_glitter_albedo.png")?, true, MipCount::All, "SnowGlitter")?;
        let snow_glitter_normals = Texture::load(&mut batch, &std::fs::read("assets/textures/snow/snow_glitter_normals.png")?, false, MipCount::All, "SnowGlitterNormals")?;
        let target_tex = rd.gr.color(&rd.gd, "SnowOutColor", GB_ALBEDO, Vec4::ZERO, ResSize::FitRender)?;
        let target_normals = rd.gr.color(&rd.gd, "SnowOutNormals", GB_NORMALS, Vec4::ZERO, ResSize::FitRender)?;
        let target_materials = rd.gr.color(&rd.gd, "SnowOutMaterials", GB_MATERIAL, Vec4::ZERO, ResSize::FitRender)?;
        let depth_proj = rd.gr.depth(&rd.gd, "TopDepthProj", ResSize::Fixed(2048, 2048))?;

        batch.finish()?;

        let snow_fullscreen = rd.create_pipeline(PipelineDesc {
            rts: vec![GB_ALBEDO, GB_NORMALS, GB_MATERIAL], // writes color, normals and materials
            name: "SnowFullscreen",
            shader: "deferred/snow/SnowFullscreen.hlsl".into(),
            input: &[],
            depth: None,
            cull: D3D12_CULL_MODE_NONE,
            ..Default::default()
        })?;

        let depth_writer = rd.create_pipeline(PipelineDesc {
            name: "ShadowDepth",
            shader: "deferred/ShadowDepth.hlsl".into(),
            input: Vertex3::LAYOUT,
            rts: vec![],
            depth: Some(Depth {
                format: GraphicsDevice::DS_FORMAT,
                func: D3D12_COMPARISON_FUNC_GREATER_EQUAL,
                write: true,
            }),
            cull: D3D12_CULL_MODE_FRONT,
            depth_bias: -20,
            slope_bias: -1.0,
            depth_clip: false,
            ..Default::default()
        })?;

        Ok(Self {
            snow: snow_fullscreen,
            depth_writer,
            snow_detail,
            snow_noise,
            snow_noise_normals,
            regular_snow_albedo,
            regular_snow_normals,
            thin_snow_albedo,
            thin_snow_normals,
            snow_glitter,
            snow_glitter_normals,
            depth_proj,
            target_tex,
            target_normals,
            target_materials,
        })
    }

    pub fn add_pass<'a>(&'a self, source: ResId, rd: &'a Renderer, gbuffer: &GBuffer, all_meshes: &[&'a Mesh], objects_va: u64, blitter: &'a Blitter, graph: &mut FrameGraph<'a>, opts: &RenderOpts) -> anyhow::Result<ResId> {
        let rs = rd.rs();
        let pipelines = rd.pipelines();

        // topmost projection
        let top_proj_v = glam::camera::lh::view::look_to_mat4(Vec3::ZERO, -Vec3::Y, Vec3::Z);
        let mut center = top_proj_v.transform_point3(Vec3::new(0., 50., 0.));
        let rad = 100.;
        let texel = 2. * rad / 2048.;
        center.x = (center.x / texel).floor() * texel;
        center.y = (center.y / texel).floor() * texel;
        let proj = glam::camera::lh::proj::directx::orthographic(
            center.x - rad, center.x + rad,
            center.y - rad, center.y + rad,
            center.z + rad, center.z - rad - 64. // extend is 64 for now
        );
        let top_vp = proj * top_proj_v;

        let proj_pass_va = rd.upload_cbuffer(&TopProjectionProps {
            vp: top_vp,
        })?;
        let draws: Vec<(&Mesh, u32)> = all_meshes.iter().enumerate()
            .map(|(idx, m)| (*m, idx as u32))
            .collect();
        graph
            .add_pass("SnowTopProj")
            .writes_depth(self.depth_proj, ResLoad::Clear)
            .exec(move |ctx| {
                rs.set_pass(ctx.cmd, proj_pass_va);
                rs.set_objects(ctx.cmd, objects_va);
                pipelines.get(self.depth_writer).bind(ctx.cmd);
                for (mesh, idx) in draws {
                    rs.set_draw_index(ctx.cmd, idx);
                    mesh.draw(ctx.cmd);
                }
                Ok(())
            });

        let pass_va = rd.upload_cbuffer(&SnowPassProps {
            source_color: rd.gr.get(source)?.srv_ptr(),
            world_normals: rd.gr.get(gbuffer.normals)?.srv_ptr(),
            world_materials: rd.gr.get(gbuffer.materials)?.srv_ptr(),
            top_depth: rd.gr.get(self.depth_proj)?.srv_ptr(),
            world_depth: rd.gr.get(gbuffer.scene_depth)?.srv_ptr(),

            snow_detail: self.snow_detail.srv_ptr(),
            snow_noise: self.snow_noise.srv_ptr(),
            snow_noise_normals: self.snow_noise_normals.srv_ptr(),
            regular_snow_albedo: self.regular_snow_albedo.srv_ptr(),
            regular_snow_normals: self.regular_snow_normals.srv_ptr(),
            thin_snow_albedo: self.thin_snow_albedo.srv_ptr(),
            thin_snow_normals: self.thin_snow_normals.srv_ptr(),
            snow_glitter: self.snow_glitter.srv_ptr(),
            snow_glitter_normals: self.snow_glitter_normals.srv_ptr(),

            _pad3: [0; 2],

            topdown_vp: top_vp
        })?;

        // snow pass
        graph
            .add_pass("SnowFullscreen")
            .reads(source)
            .reads(gbuffer.normals)
            .reads(gbuffer.materials)
            .reads(self.depth_proj)
            .reads(gbuffer.scene_depth)
            .writes(self.target_tex, ResLoad::Clear)
            .writes(self.target_normals, ResLoad::Clear)
            .writes(self.target_materials, ResLoad::Clear)
            .exec(move |ctx| {
            pipelines.get(self.snow).bind(ctx.cmd);
            rs.set_pass(ctx.cmd, pass_va);
            unsafe {
                ctx.cmd.IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
                ctx.cmd.DrawInstanced(3, 1, 0, 0);
            }
            Ok(())
        });

        // blit written normals and materials to gbuffer
        blitter.blit_to_tex(self.target_normals, gbuffer.normals, rd, graph)?;
        blitter.blit_to_tex(self.target_materials, gbuffer.materials, rd, graph)?;

        Ok(self.target_tex)
    }
}

#[derive(Debug, Copy, Clone, bytemuck::Pod, bytemuck::Zeroable)]
#[repr(C)]
struct TopProjectionProps {
    vp: Mat4
}

#[derive(Debug, Copy, Clone, bytemuck::Pod, bytemuck::Zeroable)]
#[repr(C)]
struct SnowPassProps {
    source_color: u32,
    world_normals: u32,
    world_materials: u32,
    top_depth: u32,
    world_depth: u32,

    snow_detail: u32,
    snow_noise: u32,
    snow_noise_normals: u32,
    regular_snow_albedo: u32,
    regular_snow_normals: u32,
    thin_snow_albedo: u32,
    thin_snow_normals: u32,

    snow_glitter: u32,
    snow_glitter_normals: u32,

    _pad3: [u32; 2],

    topdown_vp: Mat4
}