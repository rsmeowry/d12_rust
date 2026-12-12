use crate::render::graph::res::{ResId, ResSize};
use crate::render::mesh::DrawTopology;
use crate::render::pipeline::desc::PipelineDesc;
use crate::render::pipeline::PipelineId;
use crate::render::renderer::{Renderer, GB_ALBEDO, GB_MATERIAL, GB_NORMALS, GB_VELOCITY, SCENE_FORMAT};
use crate::render::vertex::Vertex;
use glam::{Vec4};

pub mod post;
pub mod util;
pub mod bloom;
pub mod fog;
pub mod lighting;
pub mod pbr_lighting;
pub mod sky_velocity;
pub mod transparent;
pub mod snow_renderer;

#[derive(Debug, Copy, Clone)]
pub struct GBuffer {
    pub albedo: ResId,
    pub normals: ResId,
    pub materials: ResId,
    pub velocity: ResId,
    pub scene_depth: ResId,
    pub scene_color: ResId,

    pub gpass: PipelineId,
    pub gpass_wireframe: PipelineId,
}

impl Renderer {
    pub fn build_gpass<V: Vertex>(&mut self, pass_shader: &'static str, topology: DrawTopology) -> anyhow::Result<(PipelineId, PipelineId)> {
        let gpass = self.create_pipeline(PipelineDesc {
            rts: vec![GB_ALBEDO, GB_NORMALS, GB_MATERIAL, SCENE_FORMAT, GB_VELOCITY],
            name: pass_shader.split("/").last().unwrap(),
            shader: pass_shader.into(),
            input: V::LAYOUT,
            topology: topology.to_d3d12_type(),
            ..Default::default()
        })?;
        let gpass_wireframe = self.create_pipeline(PipelineDesc {
            rts: vec![GB_ALBEDO, GB_NORMALS, GB_MATERIAL, SCENE_FORMAT, GB_VELOCITY],
            name: pass_shader.split("/").last().unwrap(),
            shader: pass_shader.into(),
            input: V::LAYOUT,
            wireframe: true,
            topology: topology.to_d3d12_type(),
            ..Default::default()
        })?;
        Ok((gpass, gpass_wireframe))
    }

    pub fn build_gbuffer<V: Vertex>(&mut self, pass_shader: &'static str, topology: DrawTopology) -> anyhow::Result<GBuffer> {
        let scene_color = self.gr.color(&self.gd, "SceneColor", SCENE_FORMAT, Vec4::ZERO, ResSize::FitRender)?; // zero: lighting/sky are blended additively on top
        let scene_depth = self.gr.depth(&self.gd, "SceneDepth", ResSize::FitRender)?;
        let albedo = self.gr.color(&self.gd, "SceneAlbedo", GB_ALBEDO, Vec4::ZERO, ResSize::FitRender)?;
        let materials = self.gr.color(&self.gd, "SceneSpecular", GB_MATERIAL, Vec4::ZERO, ResSize::FitRender)?;
        let normals = self.gr.color(&self.gd, "SceneNormals", GB_NORMALS, Vec4::ZERO, ResSize::FitRender)?;
        let velocity = self.gr.color(&self.gd, "SceneVelocity", GB_VELOCITY, Vec4::ZERO, ResSize::FitRender)?;

        let gpass = self.create_pipeline(PipelineDesc {
            rts: vec![GB_ALBEDO, GB_NORMALS, GB_MATERIAL, SCENE_FORMAT, GB_VELOCITY],
            name: "GPass",
            shader: pass_shader.into(),
            input: V::LAYOUT,
            topology: topology.to_d3d12_type(),
            ..Default::default()
        })?;
        let gpass_wireframe = self.create_pipeline(PipelineDesc {
            rts: vec![GB_ALBEDO, GB_NORMALS, GB_MATERIAL, SCENE_FORMAT, GB_VELOCITY],
            name: "GPassWireframe",
            shader: pass_shader.into(),
            input: V::LAYOUT,
            wireframe: true,
            topology: topology.to_d3d12_type(),
            ..Default::default()
        })?;

        Ok(GBuffer {
            albedo,
            normals,
            materials,
            velocity,
            scene_depth,
            scene_color,
            gpass,
            gpass_wireframe,
        })
    }
}

