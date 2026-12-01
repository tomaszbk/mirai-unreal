package unreal_fog_editor

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import fixture "project:plugins/unreal/editor/fixture/files"
import unreal "project:plugins/unreal/editor/package"
import unreal_scene "project:plugins/unreal/editor/scene"
import "mirai:project"
import evolume "mirai:engine/volume"
import render "mirai:engine/render"
import fog "plugins:fog/runtime"

// The ExponentialHeightFog of the crystal cave of Fab, a UE4 level whose sky
// reaches 838 m under the fog: a fog in the box of what the level shows, two
// actors at its corners, with Unreal's density at the height of the actor,
// its base, thinning over it by its falloff per metre in powers of e and
// holding under it. Without volumetric fog it glows with its inscattering
// color (the one it saved or the default of UE4), and without a sun nothing
// of the scene lights it. With `bEnableVolumetricFog` enabled it takes the
// volumetric albedo, scattering distribution, emissive and extinction scale
// (`volumetric_rate`). Its second fog is another in the same box, from the
// actor raised by its offset; of two height fogs, the first alone, as Unreal
// draws. Over a landscape lower than the actor, both bases are at the bottom
// of the landscape with Unreal's density there, grown by each falloff.
@(test)
the_height_fog_of_an_unreal_level_fills_its_box_with_its_density_and_glow :: proc(t:^testing.T) {
    Case :: struct {
        volumetric:bool,
        inscattering:[4]f32,
        albedo:[3]f32,
        emissive:[3]f32,
        distribution:f32,
        extinction_scale:f32,
        glow:[3]f32,
        color:[3]f32,
        anisotropy:f32,
        ground:f64, // Unreal's z of the bottom of a landscape, cm; 0: none
        start_cm:f32,
        start_m:f32,
    }
    cases:=[]Case{
        {
            volumetric=true,
            inscattering={0.171,0,1,1},
            albedo={1,1,1},
            emissive={0,0,0},
            distribution=0.2,
            extinction_scale=1.5,
            glow={0,0,0},
            color={1,1,1},
            anisotropy=0.2,
            start_cm=450,
            start_m=4.5,
        },
        {
            volumetric=true,
            inscattering={0.171,0,1,1},
            albedo={0.8,0.6,0.4},
            emissive={0.1,0.05,0},
            distribution=0.5,
            extinction_scale=1,
            glow=volumetric_glow({0.1,0.05,0},volumetric_rate(0.028094999492168427,1)),
            color={0.8,0.6,0.4},
            anisotropy=0.5,
            start_cm=-200,
            start_m=0,
        },
        {glow={0.447,0.638,1},start_cm=1570,start_m=15.7},
        {glow={0.447,0.638,1},ground=-20000,start_cm=-100,start_m=0},
    }
    directory,_:=os.temp_directory(context.temp_allocator)
    for test_case,n in cases {
        top:=fmt.tprintf("%s/mirai-fog-unreal-%d-%d",directory,os.get_pid(),n)
        os.remove_all(top)
        defer os.remove_all(top)
        root:=fmt.tprintf("%s/project",top)
        os.make_directory_all(root)
        m:=project.manifest_default("Levels")
        project.manifest_write(project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator),&m)
        os.make_directory_all(fmt.tprintf("%s/assets/Unreal/Content/Maps",root))
        _=os.write_entire_file(fmt.tprintf("%s/assets/Unreal/Levels.uproject",root),"{}")
        l:=fixture.level_begin("/Game/Maps/Mist")
        // Unreal's x, y and z in centimetres are Mirai's -z, x and y in metres: the box is 2048 m a side, from y -824.34.
        for corner,i in ([2][3]f64{{-110562,-64038,-82434},{94238,140762,122366}}) {
            marker:=fixture.actor_add(&l,fixture.engine_class(&l.w,"Actor"),fmt.tprintf("Actor_%d",i),fmt.tprintf("Corner %d",i))
            placed:=fixture.bytes_make()
            fixture.vector_property(&placed,&l.w,"RelativeLocation",corner)
            fixture.actor_set(&l,marker,fixture.component_add(&l,marker,fixture.engine_class(&l.w,"SceneComponent"),"DefaultSceneRoot",placed))
        }
        if test_case.ground!=0 {
            land:=fixture.actor_add(&l,fixture.engine_class(&l.w,"Actor"),"Landscape_0","Ground")
            placed:=fixture.bytes_make()
            fixture.vector_property(&placed,&l.w,"RelativeLocation",{0,0,test_case.ground})
            fixture.box_property(&placed,&l.w,"CachedLocalBox",{0,0,0},{12700,12700,500})
            fixture.actor_set(&l,land,fixture.component_add(&l,land,fixture.engine_class(&l.w,"LandscapeComponent"),"LandscapeComponent_0",placed))
        }
        actor:=fixture.actor_add(&l,fixture.engine_class(&l.w,"ExponentialHeightFog"),"ExponentialHeightFog_0","Mist")
        props:=fixture.bytes_make()
        fixture.vector_property(&props,&l.w,"RelativeLocation",{-420,-269.994140625,1352})
        fixture.float_property(&props,&l.w,"FogDensity",0.028094999492168427)
        if test_case.inscattering!={} {fixture.linear_color_property(&props,&l.w,"FogInscatteringColor",test_case.inscattering)}
        if test_case.volumetric {
            fixture.bool_property(&props,&l.w,"bEnableVolumetricFog",true)
            fixture.linear_color_property(&props,&l.w,"VolumetricFogAlbedo",{test_case.albedo.r,test_case.albedo.g,test_case.albedo.b,1})
            fixture.linear_color_property(&props,&l.w,"VolumetricFogEmissive",{test_case.emissive.r,test_case.emissive.g,test_case.emissive.b,1})
            fixture.float_property(&props,&l.w,"VolumetricFogScatteringDistribution",test_case.distribution)
            fixture.float_property(&props,&l.w,"VolumetricFogExtinctionScale",test_case.extinction_scale)
            if test_case.start_cm!=0 {fixture.float_property(&props,&l.w,"VolumetricFogStartDistance",test_case.start_cm)}
        } else if test_case.start_cm!=0 {
            fixture.float_property(&props,&l.w,"StartDistance",test_case.start_cm)
        }
        second:=fixture.bytes_make()
        fixture.float_property(&second,&l.w,"FogDensity",0.2)
        fixture.float_property(&second,&l.w,"FogHeightFalloff",0.1)
        fixture.float_property(&second,&l.w,"FogHeightOffset",300)
        fixture.struct_property(&props,&l.w,"SecondFogData","ExponentialHeightFogData",&second)
        component:=fixture.component_add(&l,actor,fixture.engine_class(&l.w,"ExponentialHeightFogComponent"),"HeightFogComponent0",props)
        fixture.actor_set(&l,actor,component)
        // Unreal draws the first height fog of a scene alone.
        copy:=fixture.actor_add(&l,fixture.engine_class(&l.w,"ExponentialHeightFog"),"ExponentialHeightFog_1","Mist copy")
        copied:=fixture.bytes_make()
        fixture.float_property(&copied,&l.w,"FogDensity",0.5)
        fixture.actor_set(&l,copy,fixture.component_add(&l,copy,fixture.engine_class(&l.w,"ExponentialHeightFogComponent"),"HeightFogComponent0",copied))
        level:=fmt.tprintf("%s/assets/Unreal/Content/Maps/Mist.umap",root)
        _=os.write_entire_file(level,fixture.level_bytes(&l))
        provider:=fog_unreal_default().provider
        imports:=fixture.store_open(root)
        defer fixture.store_close(imports)
        report,error:=unreal_scene.level_import(level,fixture.into(root,imports),provider.translators[:provider.count],"-")
        if !testing.expectf(t,error.code==.None,"%s",error.message) {return}
        defer unreal_scene.level_report_destroy(&report)
        for w in report.imports.warnings {
            testing.expectf(t,!strings.contains(w,"starts at the eye"),"case %d: unexpected start distance warning: %s",n,w)
        }
        types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
        scene:asset.Scene
        if !testing.expect_value(t,asset.scene_load(&scene,&types,report.scene_path),asset.Error.None) {return}
        defer asset.scene_destroy(&scene)
        // Over the ground the fog is Unreal's: at its base, the bottom of the
        // landscape 213.52 m under the actor, by e^(falloff·213.52) thicker.
        height,bottom:=13.52,-824.34
        ground:=test_case.ground!=0?test_case.ground/100:math.INF_F64
        base:=f32(min(height,ground)-bottom)
        growth:=math.exp(0.02*math.LN2*(height-min(height,ground)))
        second_growth:=math.exp(0.01*math.LN2*(height+3-min(height+3,ground)))
        found,added,far_found,far_added:=false,false,false,false
        for row in 0..<asset.scene_entity_count(&scene) {
            e:=asset.scene_entity(&scene,row)
            volume,ok:=asset.scene_get(&scene,e.id,"Fog_Volume",fog.Fog_Volume)
            if !ok {continue}
            place,bounded:=asset.scene_get(&scene,e.id,"Volume",evolume.Volume)
            testing.expectf(t,bounded && place.shape==.Box && abs(place.extents.x-1024)<1e-2 && abs(place.extents.y-1024)<1e-2 && abs(place.extents.z-1024)<1e-2,"case %d: the box of the level: %v",n,place)
            if e.name=="Mist height fog" || e.name=="Mist height second fog" {
                testing.expectf(t,test_case.volumetric,"case %d: height fog fallback only for volumetric fog",n)
                testing.expectf(t,volume.glow==test_case.inscattering.rgb && volume.color=={} && volume.anisotropy==0,"case %d (%s): height fallback glow %v, color %v, anisotropy %v",n,e.name,volume.glow,volume.color,volume.anisotropy)
                testing.expectf(t,abs(volume.start_distance-(test_case.start_m+60))<1e-5,"case %d (%s): fallback start_distance %v, not %v",n,e.name,volume.start_distance,test_case.start_m+60)
                if e.name=="Mist height fog" {
                    far_found=true
                    testing.expect(t,volume.zone.mode==.Replace && volume.zone.priority==2,"the height fog replaces volumetric past VolumetricFogDistance")
                    expected:=f32(0.028094999492168427/10*math.LN2*math.LN2*growth)
                    testing.expectf(t,abs(volume.density-expected)<1e-6*expected,"case %d: fallback density %v, not %v",n,volume.density,expected)
                    testing.expectf(t,abs(volume.base-base)<1e-2,"case %d: fallback base %v, not %v",n,volume.base,base)
                    testing.expect(t,abs(volume.falloff-f32(0.02*math.LN2))<1e-6)
                } else {
                    far_added=true
                    testing.expect(t,volume.zone.mode==.Add && volume.zone.priority==3,"the second height fog adds past VolumetricFogDistance")
                    expected:=f32(0.2/10*math.LN2*math.LN2*second_growth)
                    testing.expectf(t,abs(volume.density-expected)<1e-5*expected,"case %d: fallback second density %v, not %v",n,volume.density,expected)
                    second_base:=f32(min(height+3,ground)-bottom)
                    testing.expectf(t,abs(volume.base-second_base)<1e-2,"case %d: fallback second base %v, not %v",n,volume.base,second_base)
                    testing.expect(t,abs(volume.falloff-f32(0.01*math.LN2))<1e-6)
                }
                continue
            }
            expected_glow:=([3]f32{}) if (test_case.volumetric && e.name!="Mist") else test_case.glow
            testing.expectf(t,volume.glow==expected_glow && volume.color==test_case.color && abs(volume.anisotropy-test_case.anisotropy)<1e-6,"case %d (%s): glow %v (expected %v), color %v, anisotropy %v",n,e.name,volume.glow,expected_glow,volume.color,volume.anisotropy)
            testing.expectf(t,abs(volume.start_distance-test_case.start_m)<1e-5,"case %d (%s): start_distance %v, not %v",n,e.name,volume.start_distance,test_case.start_m)
            if e.name=="Mist" {
                found=true
                transform,_:=asset.scene_get(&scene,e.id,"Transform",core.Transform)
                testing.expectf(t,abs(transform.position.y-199.66)<1e-2,"case %d: the box is centred at %v",n,transform.position)
                expected:=f32((volumetric_rate(0.028094999492168427,f64(test_case.extinction_scale)) if test_case.volumetric else 0.028094999492168427/10*math.LN2*math.LN2)*growth)
                testing.expectf(t,abs(volume.density-expected)<1e-6*expected,"case %d: density %v, not %v",n,volume.density,expected)
                testing.expectf(t,abs(volume.base-base)<1e-2,"case %d: base %v m over the bottom, not %v",n,volume.base,base)
                testing.expect(t,abs(volume.falloff-f32(0.02*math.LN2))<1e-6)
                continue
            }
            added=true
            testing.expectf(t,e.name=="Mist second fog","only the first height fog and its second: %s",e.name)
            testing.expect(t,volume.zone.mode==.Add,"the second fog adds to the first")
            expected:=f32((volumetric_rate(0.2,f64(test_case.extinction_scale)) if test_case.volumetric else 0.2/10*math.LN2*math.LN2)*second_growth)
            testing.expectf(t,abs(volume.density-expected)<1e-5*expected,"case %d: second density %v, not %v",n,volume.density,expected)
            second_base:=f32(min(height+3,ground)-bottom)
            testing.expectf(t,abs(volume.base-second_base)<1e-2,"case %d: second base %v, not %v",n,volume.base,second_base)
            testing.expect(t,abs(volume.falloff-f32(0.01*math.LN2))<1e-6)
        }
        testing.expectf(t,found,"case %d: the fog is an entity with the label of its actor",n)
        testing.expectf(t,added,"case %d: its second fog is another",n)
        testing.expectf(t,far_found==test_case.volumetric,"case %d: volumetric fog emits its height-fog fallback",n)
        testing.expectf(t,far_added==test_case.volumetric,"case %d: volumetric fog emits its second height-fog fallback",n)
    }
}

// The crystal cave of Fab under its SkyAtmosphere: Unreal adds to the glow of
// its height fog the light of the sky of the atmosphere far away, lit by its
// warm sun of 25 lux 38° over the horizon, which takes the violet of its
// inscattering color toward beige; with no atmosphere the glow is that color
// alone. Its fog has no color, so neither the sky nor its lights scatter in
// it, and its lobe around the sun is a warning that it is left out; with a
// black directional color and no atmosphere, no warning.
@(test)
under_a_sky_atmosphere_the_height_fog_glows_with_the_light_of_its_sky :: proc(t:^testing.T) {
    Case :: struct {atmosphere,volumetric:bool,sky:[3]f32,directional:[3]f32}
    lobe_color:=[3]f32{0.117158,0.107912,0.25}
    cases:=[]Case{
        {atmosphere=true,volumetric=true,sky={0.413,0.350,0.184},directional=lobe_color},
        {atmosphere=true,volumetric=false,sky={0.413,0.350,0.184},directional=lobe_color},
        {volumetric=true,directional=lobe_color},
        {},
    }
    exponent:=f32(12)
    inscattering:=[3]f32{0.171429,0,1}
    directory,_:=os.temp_directory(context.temp_allocator)
    for test_case,n in cases {
        top:=fmt.tprintf("%s/mirai-fog-sky-%d-%d",directory,os.get_pid(),n)
        os.remove_all(top)
        defer os.remove_all(top)
        root:=fmt.tprintf("%s/project",top)
        os.make_directory_all(root)
        m:=project.manifest_default("Levels")
        project.manifest_write(project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator),&m)
        os.make_directory_all(fmt.tprintf("%s/assets/Unreal/Content/Maps",root))
        l:=fixture.level_begin("/Game/Maps/Cave")
        for corner,i in ([2][3]f64{{-5000,-5000,-1000},{5000,5000,3000}}) {
            marker:=fixture.actor_add(&l,fixture.engine_class(&l.w,"Actor"),fmt.tprintf("Actor_%d",i),fmt.tprintf("Corner %d",i))
            placed:=fixture.bytes_make()
            fixture.vector_property(&placed,&l.w,"RelativeLocation",corner)
            fixture.actor_set(&l,marker,fixture.component_add(&l,marker,fixture.engine_class(&l.w,"SceneComponent"),"DefaultSceneRoot",placed))
        }
        sun:=fixture.actor_add(&l,fixture.engine_class(&l.w,"DirectionalLight"),"DirectionalLight_0","Sun")
        lit:=fixture.bytes_make()
        fixture.bool_property(&lit,&l.w,"bUsedAsAtmosphereSunLight",true)
        fixture.float_property(&lit,&l.w,"Temperature",2877.143)
        fixture.bool_property(&lit,&l.w,"bUseTemperature",true)
        fixture.float_property(&lit,&l.w,"Intensity",25)
        fixture.rotator_property(&lit,&l.w,"RelativeRotation",{-38.3139,608.7966,-25.9657})
        fixture.actor_set(&l,sun,fixture.component_add(&l,sun,fixture.engine_class(&l.w,"DirectionalLightComponent"),"LightComponent0",lit))
        if test_case.atmosphere {
            air:=fixture.actor_add(&l,fixture.engine_class(&l.w,"SkyAtmosphere"),"SkyAtmosphere_0","SkyAtmosphere")
            props:=fixture.bytes_make()
            fixture.linear_color_property(&props,&l.w,"RayleighScattering",{0.175287,0.409607,1,30.211479})
            fixture.actor_set(&l,air,fixture.component_add(&l,air,fixture.engine_class(&l.w,"SkyAtmosphereComponent"),"SkyAtmosphereComponent0",props))
        }
        actor:=fixture.actor_add(&l,fixture.engine_class(&l.w,"ExponentialHeightFog"),"ExponentialHeightFog_0","Mist")
        props:=fixture.bytes_make()
        fixture.vector_property(&props,&l.w,"RelativeLocation",{-420,-269.994140625,1352})
        fixture.float_property(&props,&l.w,"FogDensity",0.028094999492168427)
        fixture.linear_color_property(&props,&l.w,"FogInscatteringColor",{inscattering.r,inscattering.g,inscattering.b,1})
        d:=test_case.directional
        fixture.linear_color_property(&props,&l.w,"DirectionalInscatteringColor",{d.r,d.g,d.b,1})
        fixture.float_property(&props,&l.w,"DirectionalInscatteringExponent",exponent)
        if test_case.volumetric {fixture.bool_property(&props,&l.w,"bEnableVolumetricFog",true)}
        fixture.actor_set(&l,actor,fixture.component_add(&l,actor,fixture.engine_class(&l.w,"ExponentialHeightFogComponent"),"HeightFogComponent0",props))
        level:=fmt.tprintf("%s/assets/Unreal/Content/Maps/Cave.umap",root)
        _=os.write_entire_file(level,fixture.level_bytes(&l))
        provider:=fog_unreal_default().provider
        imports:=fixture.store_open(root)
        defer fixture.store_close(imports)
        report,error:=unreal_scene.level_import(level,fixture.into(root,imports),provider.translators[:provider.count],"-")
        if !testing.expectf(t,error.code==.None,"%s",error.message) {return}
        defer unreal_scene.level_report_destroy(&report)
        for w in report.imports.warnings {
            testing.expectf(t,!strings.contains(w,"starts at the eye"),"case %d: unexpected start distance warning: %s",n,w)
        }
        lobe:=false
        for w in report.imports.warnings {
            lobe||=strings.contains(w,"glow around its sun") && strings.contains(w,"left out")
        }
        has_lobe:=test_case.directional!={}
        testing.expectf(t,lobe==has_lobe,"case %d: what remains of the glow around the sun is a warning",n)
        types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
        scene:asset.Scene
        if !testing.expect_value(t,asset.scene_load(&scene,&types,report.scene_path),asset.Error.None) {return}
        defer asset.scene_destroy(&scene)
        imported:=false
        for row in 0..<asset.scene_entity_count(&scene) {
            if _,imported=asset.scene_get(&scene,asset.scene_entity(&scene,row).id,"Sun",render.Sun);imported {break}
        }
        if !testing.expectf(t,imported,"case %d: the sun is imported",n) {continue}
        found,far_found:=false,false
        for row in 0..<asset.scene_entity_count(&scene) {
            e:=asset.scene_entity(&scene,row)
            volume,ok:=asset.scene_get(&scene,e.id,"Fog_Volume",fog.Fog_Volume)
            if !ok {continue}
            if e.name=="Mist height fog" {
                far_found=true
                sky:=volume.glow-inscattering
                for c in 0..<3 {testing.expectf(t,abs(sky[c]-test_case.sky[c])<=0.05*max(test_case.sky[c],0.01),"case %d: fallback sky adds %v to the glow, not %v",n,sky,test_case.sky)}
                testing.expectf(t,volume.color=={} && volume.anisotropy==0,"case %d: fallback height fog scatters no light: %v %v",n,volume.color,volume.anisotropy)
                continue
            }
            if e.name!="Mist" {continue}
            found=true
            if test_case.volumetric {
                testing.expectf(t,volume.color=={1,1,1} && abs(volume.anisotropy-0.2)<1e-6 && volume.glow=={},"case %d: volumetric fog uses albedo/anisotropy/emissive: %v %v %v",n,volume.color,volume.anisotropy,volume.glow)
                continue
            }
            sky:=volume.glow-inscattering
            for c in 0..<3 {testing.expectf(t,abs(sky[c]-test_case.sky[c])<=0.05*max(test_case.sky[c],0.01),"case %d: the sky adds %v to the glow, not %v",n,sky,test_case.sky)}
            testing.expectf(t,volume.color=={} && volume.anisotropy==0,"case %d: the height fog scatters no light of the scene: %v %v",n,volume.color,volume.anisotropy)
        }
        testing.expectf(t,found,"case %d: the fog is an entity",n)
        testing.expectf(t,far_found==test_case.volumetric,"case %d: volumetric fog has a height-fog fallback",n)
    }
}

// The height fog of Dreamscape's DemoMap as its fields were recorded
// (FogDensity 0.021428, FogHeightFalloff 0.3, StartDistance 1571.43 cm, the
// actor at z -2354.72 cm) seen from 116.99 m under Mirai's origin, 93.45 m
// under the actor, with its base on the bottom of the landscape 146 m under
// the origin. What Unreal's height fog lets through a ray of `d` metres from
// the eye, 2 to the minus its line integral from the start distance on (that
// integral (1 - 2^-F)/F times the density where the ray starts over its
// length, F the falloff times the rise of the ray), is what the imported
// medium lets through by Beer-Lambert, level and rising.
@(test)
the_imported_height_fog_lets_through_what_unreals_does :: proc(t:^testing.T) {
    Case :: struct {d,rise,through:f64}
    // through: Unreal's, worked out by hand from the recorded fields.
    cases:=[]Case{
        {20,0,0.970},{50,0,0.782},{100,0,0.546},{300,0,0.130},
        {50,0.0559,0.789},{100,0.0559,0.567},{300,0.0559,0.181},
    }
    density,falloff,height,start:=0.021428,0.3,-23.5472,15.7143
    eye,ground:=-116.992,-146.0
    rate,thinning:=fog_density_rate(density),fog_falloff_rate(falloff)
    base:=fog_base(height,ground)
    at_base:=rate*fog_growth(f32(thinning),height,base)
    for c in cases {
        // Unreal's, in its own units: per centimetre in powers of two.
        unreal:=1.0
        if c.d*100>start*100 {
            from:=(eye+start*c.rise-height)*100
            origin:=density/1000*math.pow(2,-falloff/1000*from)
            f:=falloff/1000*(c.d-start)*c.rise*100
            line:=f>1e-6?(1-math.pow(2,-f))/f:math.LN2
            unreal=math.pow(2,-origin*line*(c.d-start)*100)
        }
        testing.expectf(t,abs(unreal-c.through)<2e-3,"%v m rising %v: Unreal lets through %v, not %v",c.d,c.rise,unreal,c.through)
        // Mirai's: the density at the base thinning by e^(-falloff * height over it), integrated from the start.
        stopped:=0.0
        if c.d>start {
            n:=4096
            step:=(c.d-start)/f64(n)
            for i in 0..<n {
                y:=eye+(start+(f64(i)+0.5)*step)*c.rise
                stopped+=at_base*math.exp(-thinning*max(y-base,0))*step
            }
        }
        mirai:=math.exp(-stopped)
        testing.expectf(t,abs(mirai-unreal)<1e-3,"%v m rising %v: the imported fog lets through %v, Unreal %v",c.d,c.rise,mirai,unreal)
    }
}

// UE5 ExponentialHeightFog with bEnableVolumetricFog enabled (CyberAlley_WP):
// volumetric for VolumetricFogDistance (16 m) with VolumetricFogExtinctionScale 5
// and glow 0, then past 16 m falls back to height fog with teal
// FogInscatteringLuminance (0, 0.671875, 0.895833) at height-fog density.
@(test)
volumetric_fog_falls_back_to_height_fog_inscattering_past_volumetric_distance :: proc(t:^testing.T) {
    Case :: struct {start_cm,vol_dist_cm,expected_far_start_m:f32}
    cases:=[]Case{
        {start_cm=200,vol_dist_cm=1600,expected_far_start_m=16},
        {start_cm=3000,vol_dist_cm=1600,expected_far_start_m=30},
    }
    teal:=[4]f32{0,0.671875,0.895833,1}
    directory,_:=os.temp_directory(context.temp_allocator)
    for tc,n in cases {
        top:=fmt.tprintf("%s/mirai-fog-fallback-%d-%d",directory,os.get_pid(),n)
        os.remove_all(top)
        defer os.remove_all(top)
        root:=fmt.tprintf("%s/project",top)
        os.make_directory_all(root)
        m:=project.manifest_default("Alley")
        project.manifest_write(project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator),&m)
        os.make_directory_all(fmt.tprintf("%s/assets/Unreal/Content/Maps",root))
        l:=fixture.level_begin("/Game/Maps/Alley")
        versions:=make([]fixture.Version,2,context.temp_allocator)
        versions[0]={unreal.RELEASE_OBJECT_VERSION,44}
        versions[1]={unreal.UE5_MAIN_STREAM_VERSION,59}
        l.w.desc.versions=versions
        for corner,i in ([2][3]f64{{-10000,-10000,-1000},{10000,10000,5000}}) {
            marker:=fixture.actor_add(&l,fixture.engine_class(&l.w,"Actor"),fmt.tprintf("Actor_%d",i),fmt.tprintf("Corner %d",i))
            placed:=fixture.bytes_make()
            fixture.vector_property(&placed,&l.w,"RelativeLocation",corner)
            fixture.actor_set(&l,marker,fixture.component_add(&l,marker,fixture.engine_class(&l.w,"SceneComponent"),"DefaultSceneRoot",placed))
        }
        actor:=fixture.actor_add(&l,fixture.engine_class(&l.w,"ExponentialHeightFog"),"ExponentialHeightFog_0","AlleyFog")
        props:=fixture.bytes_make()
        fixture.vector_property(&props,&l.w,"RelativeLocation",{295,-54,135})
        fixture.float_property(&props,&l.w,"FogDensity",0.035)
        fixture.float_property(&props,&l.w,"FogHeightFalloff",1.125)
        fixture.linear_color_property(&props,&l.w,"FogInscatteringLuminance",teal)
        fixture.float_property(&props,&l.w,"StartDistance",tc.start_cm)
        fixture.bool_property(&props,&l.w,"bEnableVolumetricFog",true)
        fixture.float_property(&props,&l.w,"VolumetricFogExtinctionScale",5)
        fixture.float_property(&props,&l.w,"VolumetricFogDistance",tc.vol_dist_cm)
        fixture.actor_set(&l,actor,fixture.component_add(&l,actor,fixture.engine_class(&l.w,"ExponentialHeightFogComponent"),"HeightFogComponent0",props))
        level_path:=fmt.tprintf("%s/assets/Unreal/Content/Maps/Alley.umap",root)
        _=os.write_entire_file(level_path,fixture.level_bytes(&l))
        provider:=fog_unreal_default().provider
        imports:=fixture.store_open(root)
        defer fixture.store_close(imports)
        report,error:=unreal_scene.level_import(level_path,fixture.into(root,imports),provider.translators[:provider.count],"-")
        if !testing.expectf(t,error.code==.None,"%s",error.message) {return}
        defer unreal_scene.level_report_destroy(&report)
        types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
        scene:asset.Scene
        if !testing.expect_value(t,asset.scene_load(&scene,&types,report.scene_path),asset.Error.None) {return}
        defer asset.scene_destroy(&scene)

        near_ok,far_ok:=false,false
        for row in 0..<asset.scene_entity_count(&scene) {
            e:=asset.scene_entity(&scene,row)
            v,ok:=asset.scene_get(&scene,e.id,"Fog_Volume",fog.Fog_Volume)
            if !ok {continue}
            switch e.name {
            case "AlleyFog":
                near_ok=true
                testing.expect_value(t,v.start_distance,f32(0))
                testing.expect_value(t,v.color,[3]f32{1,1,1})
                testing.expect_value(t,v.glow,[3]f32{0,0,0})
                expected:=f32(volumetric_rate(0.035,5))
                testing.expectf(t,abs(v.density-expected)<1e-6*expected,"case %d: volumetric density %v, expected %v",n,v.density,expected)
            case "AlleyFog height fog":
                far_ok=true
                testing.expect_value(t,v.zone.mode,evolume.Zone_Mode.Replace)
                testing.expect_value(t,v.zone.priority,i32(2))
                testing.expectf(t,abs(v.start_distance-tc.expected_far_start_m)<1e-5,"case %d: far start %v, expected %v",n,v.start_distance,tc.expected_far_start_m)
                testing.expect_value(t,v.color,[3]f32{0,0,0})
                testing.expect_value(t,v.anisotropy,f32(0))
                testing.expect_value(t,v.glow,teal.rgb)
                expected:=f32(fog_density_rate(0.035))
                testing.expectf(t,abs(v.density-expected)<1e-6*expected,"case %d: height density %v, expected %v",n,v.density,expected)
                expected_falloff:=f32(fog_falloff_rate(1.125))
                testing.expectf(t,abs(v.falloff-expected_falloff)<1e-6,"case %d: height falloff %v, expected %v",n,v.falloff,expected_falloff)
            case:
                testing.expectf(t,false,"case %d: unexpected fog volume %s",n,e.name)
            }
        }
        testing.expectf(t,near_ok,"case %d: volumetric fog entity present",n)
        testing.expectf(t,far_ok,"case %d: height-fog fallback entity present",n)
    }
}
