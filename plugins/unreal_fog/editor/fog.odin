package unreal_fog_editor

import "core:fmt"
import "core:math"
import "project:plugins/unreal/editor/level"
import unreal "project:plugins/unreal/editor/package"
import unreal_scene "project:plugins/unreal/editor/scene"
import evolume "mirai:engine/volume"
import mm "mirai:std/math"
import fog "plugins:fog/runtime"

// The height fog of an Unreal level imported by the editor: a fog that thins
// with the height over where the actor is, and its second fog
// (SecondFogData) another one added to it over where the actor is raised by
// its offset. Unreal's fills the world; a fog of Mirai fills a box, that of
// what the level shows, with its base, where it has its density, at the
// bottom of its landscape or, without one under the actor, at the height of
// the actor: over it both thin alike, and under it Unreal's grows without
// end and Mirai's holds.
// Unreal's height falloff is FogHeightFalloff/1000 per centimetre in powers
// of two; its density FogDensity/1000 per centimetre, but its line integral of
// that density carries ln 2 once more (fog_density_rate). Where it is thick, Unreal's fog shows its
// FogInscatteringLuminance whatever lights it, and under a SkyAtmosphere the
// light of the sky of the atmosphere too (unreal_scene.fog_sky): Mirai's
// glow, with no color, so that no light of the scene scatters in it, as none
// reaches Unreal's height fog. The lobe Unreal adds around its sun is left
// out with a warning.
// Unreal's volumetric fog (`bEnableVolumetricFog`), which lights the medium by
// the scene, maps directly to Mirai's volumetric fog: its `VolumetricFogAlbedo`
// becomes `color`, `VolumetricFogScatteringDistribution` becomes `anisotropy`,
// `VolumetricFogEmissive` becomes `glow`, and `FogDensity` is scaled by
// Unreal's `0.5 * VolumetricFogExtinctionScale` match factor (`volumetric_rate`).
// Past `VolumetricFogDistance` from `VolumetricFogStartDistance` (and at least
// `StartDistance`), Unreal falls back to height fog: Mirai emits an overriding
// `Fog_Volume` starting at that distance with the height-fog density
// (`fog_density_rate`), black `color`, and `FogInscatteringLuminance` (plus
// atmosphere sky) as `glow`. Without `bEnableVolumetricFog`, Mirai translates
// Unreal's height fog alone. `StartDistance` (or `VolumetricFogStartDistance`
// when volumetric) becomes `start_distance` in metres. What else depends on
// the eye (where the fog stops being drawn and the opacity it stops at) and
// its cubemap colors are left out with a warning.
// Unreal draws one height fog in a scene, the first: so does the import.
@(storage)
Fog_Unreal :: struct {provider:unreal_scene.Translator_Provider}

fog_unreal_default :: proc() -> (f:Fog_Unreal) {
    f.provider.count=1
    f.provider.translators[0]={classes={0="ExponentialHeightFog"},translate=fogs_translate}
    return
}

// FogHeightFalloff of Unreal as its height fog takes it, per metre in powers
// of e.
fog_falloff_rate :: proc(unreal_falloff:f64) -> f64 {return unreal_falloff/10*math.LN2}

// FogDensity of Unreal as the light its height fog lets through shows it: the
// extinction per metre in powers of e. Its density thins in powers of two, but
// its line integral is (1 - 2^-F)/F times the density over the length, ln 2
// times that of the density, and what it lets through is 2 to the minus that:
// e^(-FogDensity/1000 per cm * ln2 * ln2 * length).
fog_density_rate :: proc(unreal_density:f64) -> f64 {return unreal_density/10*math.LN2*math.LN2}

// The bottom of the landscape of a level in Mirai's space, the lowest ground
// a view stands on; +inf without one.
ground_bottom :: proc(d:^level.Document) -> f64 {
    bottom:=math.INF_F64
    meshes:=make(map[string]level.Mesh_Box,context.temp_allocator)
    for component,k in d.components {
        if component.class.name!="LandscapeComponent" {continue}
        if b,ok:=level.component_bounds(d,k,&meshes);ok {bottom=min(bottom,f64(b.min.y))}
    }
    return bottom
}

// The base of a fog of Mirai for a height fog of Unreal at a height: the
// bottom of the landscape when it is lower, else that height. Mirai's fog
// holds its density under its base where Unreal's grows on, so a base on the
// ground gives Unreal's fog wherever a view stands.
fog_base :: proc(height,ground:f64) -> f64 {return min(height,ground)}

// How much thicker than at a height a fog that thins by falloff per metre in
// powers of e is at its base, lower.
fog_growth :: proc(falloff:f32,height,base:f64) -> f64 {return math.exp(f64(falloff)*(height-base))}

// FogDensity as Unreal's volumetric fog converts it to extinction per metre:
// FogDensity / 1000 per cm * 100 cm/m * 0.5 (MatchHeightFogFactor) * ExtinctionScale.
volumetric_rate :: proc(unreal_density,extinction_scale:f64) -> f64 {
    return max(unreal_density,0)*0.05*max(extinction_scale,0)
}

// VolumetricFogEmissive as Unreal scales it (1/10000 nits/cm = 0.01 nits/m) into
// Mirai's thick-fog glow (nits = emission_per_m / density), matching Unreal's
// emission per metre at the fog's base density.
volumetric_glow :: proc(emissive:[3]f32,density:f64) -> (glow:[3]f32) {
    if !(density>0) {return}
    scale:=f32(0.01/density)
    return {max(emissive.r,0)*scale,max(emissive.g,0)*scale,max(emissive.b,0)*scale}
}

// The main-stream version of a package from which Unreal reads
// FogInscatteringLuminance and DirectionalInscatteringLuminance; before it
// it takes the colors FogInscatteringColor and DirectionalInscatteringColor
// for them, which have defaults of their own.
INSCATTERING_LUMINANCE_VERSION :: 47
INSCATTERING_COLOR_DEFAULT :: [3]f32{0.447,0.638,1}
DIRECTIONAL_COLOR_DEFAULT :: [3]f32{0.25,0.25,0.125}

// The anisotropy Mirai's fog takes, as it clamps it.
ANISOTROPY_MOST :: 0.95

@(private)
Height_Fog :: struct {
    glow:[3]f32,
    lobe:[3]f32,
    exponent:f64,
    start:f64, // metres
}

@(private)
height_fog_read :: proc(c:^unreal_scene.Context,ref:level.Ref,label:string,sky:unreal_scene.Fog_Sky) -> (h:Height_Fog) {
    d:=c.d
    version,versioned:=unreal.custom_version(level.library_package(d.library,int(ref.pkg)),unreal.UE5_MAIN_STREAM_VERSION)
    glow,directional:[3]f32
    if versioned && version>=INSCATTERING_LUMINANCE_VERSION {
        glow,_=unreal_scene.color_of(d,ref,"FogInscatteringLuminance",{})
        directional,_=unreal_scene.color_of(d,ref,"DirectionalInscatteringLuminance",{})
    } else {
        glow,_=unreal_scene.color_of(d,ref,"FogInscatteringColor",INSCATTERING_COLOR_DEFAULT)
        directional,_=unreal_scene.color_of(d,ref,"DirectionalInscatteringColor",DIRECTIONAL_COLOR_DEFAULT)
    }
    cubemap,_:=level.reference_property(d,ref,"InscatteringColorCubemap")
    if cubemap!=0 {
        unreal_scene.warn(c,"%s: Unreal colors its fog from a cubemap; Mirai's fog takes the light around it instead and glows only with the light of the atmosphere",label)
        glow,directional={},{}
    }
    ambient,_:=unreal_scene.color_of(d,ref,"SkyAtmosphereAmbientContributionColorScale",{1,1,1})
    glow+=sky.ambient*ambient
    // Unreal goes from its glow and its lobe to the light of its sky light by this share.
    sky_share,_:=level.real_of(d,ref,"SkyLightCaptureAffectsHeightFogStrength",0)
    kept:=f32(1-clamp(sky_share,0,1))
    h.glow=glow*kept
    // The lobe Unreal adds around the sun: its directional luminance times the luminance of the sun, and the sun through the atmosphere.
    h.lobe=(directional*sky.sun_luminance+(cubemap!=0?{}:sky.sun))*kept
    h.exponent,_=level.real_of(d,ref,"DirectionalInscatteringExponent",4)
    start,_:=level.real_of(d,ref,"StartDistance",0)
    h.start=max(start,0)/100
    return
}

fogs_translate :: proc(c:^unreal_scene.Context,actors:[]int) -> int {
    unreal_scene.zone(c,"fog.translate")
    d:=c.d
    translated:=0
    // What the level shows, which the fog fills, and the light its sky gives it.
    box:=mm.AABB_EMPTY
    sky:unreal_scene.Fog_Sky
    if len(actors)>0 {
        meshes:=make(map[string]level.Mesh_Box,context.temp_allocator)
        for _,a in d.actors {box=mm.aabb_merge(box,level.actor_bounds(d,a,&meshes))}
        sky=unreal_scene.fog_sky(c)
    }
    size:=mm.aabb_size(box)
    ground:=ground_bottom(d)
    for a in actors {
        root:=d.actors[a].root
        if root<0 {continue}
        if translated>0 {
            unreal_scene.warn(c,"%s: Unreal draws only the first height fog of a scene; this one is left out",d.actors[a].label)
            continue
        }
        ref:=d.components[root].ref
        label:=d.actors[a].label
        if mm.aabb_is_empty(box) || !(size.x>0 && size.y>0 && size.z>0) {
            unreal_scene.warn(c,"%s: the level shows nothing around its height fog for it to fill; it is left out",label)
            continue
        }
        world,_,error:=level.actor_world(d,a)
        if error.code!=.None {continue}
        volumetric,_:=level.bool_of(d,ref,"bEnableVolumetricFog",false)
        density,_:=level.real_of(d,ref,"FogDensity",0.02)
        falloff,_:=level.real_of(d,ref,"FogHeightFalloff",0.2)
        volume:=fog.FOG_VOLUME_DEFAULT
        extinction_scale:=1.0
        hf:=height_fog_read(c,ref,label,sky)
        if volumetric {
            albedo,_:=unreal_scene.color_of(d,ref,"VolumetricFogAlbedo",{1,1,1})
            emissive,_:=unreal_scene.color_of(d,ref,"VolumetricFogEmissive",{})
            spread,_:=level.real_of(d,ref,"VolumetricFogScatteringDistribution",0.2)
            extinction_scale,_=level.real_of(d,ref,"VolumetricFogExtinctionScale",1)
            vstart,_:=level.real_of(d,ref,"VolumetricFogStartDistance",0)
            rate:=volumetric_rate(density,extinction_scale)
            volume.color={clamp(albedo.r,0,1),clamp(albedo.g,0,1),clamp(albedo.b,0,1)}
            volume.anisotropy=f32(clamp(spread,-ANISOTROPY_MOST,ANISOTROPY_MOST))
            volume.glow=volumetric_glow(emissive,rate)
            volume.density=f32(rate)
            volume.start_distance=f32(max(vstart,0)/100)
        } else {
            volume.color,volume.anisotropy={},0
            volume.glow=hf.glow
            volume.density=f32(fog_density_rate(density))
            volume.start_distance=f32(hf.start)
        }
        volume.falloff=f32(fog_falloff_rate(falloff))
        volume.zone.blend=0
        height:=f64(world.position.y)
        base:=fog_base(height,ground)
        growth:=fog_growth(volume.falloff,height,base)
        volume.density*=f32(growth)
        volume.base=f32(base)-box.min.y
        place:=evolume.box(mm.aabb_half(box))
        key:=unreal_scene.actor_key(c,a)
        e,made:=unreal_scene.entity_make(c,0,key,label,{position=mm.aabb_center(box),rotation=1,scale=1})
        if !made || !unreal_scene.component_set(c,e,"Fog_Volume",&volume) || !unreal_scene.component_set(c,e,"Volume",&place) {return translated}
        second:=unreal_scene.struct_chain(d,ref,"SecondFogData")
        second_density,_:=unreal_scene.chain_real(&second,"FogDensity",0)
        second_falloff,second_offset:=0.2,0.0
        second_growth,second_base:=1.0,0.0
        if second_density>0 {
            second_falloff,_=unreal_scene.chain_real(&second,"FogHeightFalloff",0.2)
            second_offset,_=unreal_scene.chain_real(&second,"FogHeightOffset",0)
            added:=volume
            added.density=f32(volumetric_rate(second_density,extinction_scale) if volumetric else fog_density_rate(second_density))
            if volumetric {added.glow={}}
            added.falloff=f32(fog_falloff_rate(second_falloff))
            raised:=height+second_offset/100
            second_base=fog_base(raised,ground)
            second_growth=fog_growth(added.falloff,raised,second_base)
            added.density*=f32(second_growth)
            added.base=f32(second_base)-box.min.y
            // Added over the first, which it comes after.
            added.zone.mode,added.zone.priority=.Add,1
            child,child_made:=unreal_scene.entity_make(c,e,fmt.tprintf("%s|second fog",key),fmt.tprintf("%s second fog",label),{rotation=1,scale=1})
            if !child_made || !unreal_scene.component_set(c,child,"Fog_Volume",&added) || !unreal_scene.component_set(c,child,"Volume",&place) {return translated}
        }
        if volumetric {
            // Past VolumetricFogDistance, Unreal falls back from volumetric fog to height fog:
            // an overriding Fog_Volume at that start distance restores the height-fog density
            // and FogInscatteringLuminance glow (with no scene scattering).
            distance,_:=level.real_of(d,ref,"VolumetricFogDistance",6000)
            height_start:=f32(max(f64(volume.start_distance)+max(distance,0)/100,hf.start))
            far:=fog.FOG_VOLUME_DEFAULT
            far.color,far.anisotropy={},0
            far.glow=hf.glow
            far.density=f32(fog_density_rate(density)*growth)
            far.falloff=volume.falloff
            far.base=volume.base
            far.start_distance=height_start
            far.zone.blend=0
            far.zone.mode,far.zone.priority=.Replace,2
            far_child,far_made:=unreal_scene.entity_make(c,e,fmt.tprintf("%s|height fog",key),fmt.tprintf("%s height fog",label),{rotation=1,scale=1})
            if !far_made || !unreal_scene.component_set(c,far_child,"Fog_Volume",&far) || !unreal_scene.component_set(c,far_child,"Volume",&place) {return translated}
            if second_density>0 {
                far_second:=far
                far_second.density=f32(fog_density_rate(second_density)*second_growth)
                far_second.falloff=f32(fog_falloff_rate(second_falloff))
                far_second.base=f32(second_base)-box.min.y
                far_second.zone.mode=density>0?.Add:.Replace
                far_second.zone.priority=3
                far_second_child,far_second_made:=unreal_scene.entity_make(c,e,fmt.tprintf("%s|height second fog",key),fmt.tprintf("%s height second fog",label),{rotation=1,scale=1})
                if !far_second_made || !unreal_scene.component_set(c,far_second_child,"Fog_Volume",&far_second) || !unreal_scene.component_set(c,far_second_child,"Volume",&place) {return translated}
            }
        }
        unreal_scene.warn(c,"%s: Unreal's height fog fills the world; Mirai's fills the box of what the level shows, %.3g by %.3g by %.3g m, and past it the haze is the air of the Sky",label,size.x,size.y,size.z)
        if volume.base>0 {unreal_scene.warn(c,"%s: under %s Unreal's fog grows thicker without end, %.3g times at the bottom of the level, %.3g m lower; Mirai's holds its density there",label,base<height?"the bottom of the landscape":"the height of its actor",math.exp(f64(volume.falloff*volume.base)),volume.base)}
        if hf.lobe!={} {
            from,_:=level.real_of(d,ref,"DirectionalInscatteringStartDistance",10000)
            unreal_scene.warn(c,"%s: Unreal adds to its fog a glow around its sun past %.3g m from the eye, %v nits looking at it and the power %.3g of the cosine away from it; Mirai's height fog glows alike toward every side and scatters no light of the scene, so it is left out",label,from/100,hf.lobe,hf.exponent)
        }
        if opacity,_:=level.real_of(d,ref,"FogMaxOpacity",1);opacity<1 {unreal_scene.warn(c,"%s: its fog stops at an opacity of %.2g in Unreal; a medium in Mirai lets less through the more of it there is",label,opacity)}
        if cutoff,_:=level.real_of(d,ref,"FogCutoffDistance",0);cutoff>0 {unreal_scene.warn(c,"%s: its fog stops %.3g m from the eye in Unreal; Mirai's medium is in the world and goes on to the sky",label,cutoff/100)}
        if end,_:=level.real_of(d,ref,"EndDistance",0);end>0 {unreal_scene.warn(c,"%s: its fog thickens only to %.3g m from the eye in Unreal; Mirai's medium thickens all the way",label,end/100)}
        translated+=1
    }
    return translated
}
