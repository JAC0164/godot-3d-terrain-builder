shader_type spatial;
render_mode blend_mix, depth_draw_always, cull_back, diffuse_burley, specular_schlick_ggx;

uniform vec4 water_color : source_color = vec4(0.12, 0.38, 0.55, 0.72);
uniform sampler2D albedo_texture : source_color, filter_linear_mipmap, repeat_enable;
uniform bool use_albedo_texture = false;
uniform sampler2D normal_texture : hint_normal, filter_linear_mipmap, repeat_enable;
uniform bool use_normal_texture = false;
uniform sampler2D screen_texture : hint_screen_texture, filter_linear_mipmap;
uniform sampler2D depth_texture : hint_depth_texture, filter_nearest;
uniform float tile_scale = 0.1666667;
uniform float flow_speed = 0.03;
uniform vec2 flow_direction = vec2(0.845, 0.533);
uniform float roughness_value : hint_range(0.0, 1.0) = 0.18;
uniform float normal_strength : hint_range(0.0, 4.0) = 0.8;
uniform float refraction_strength : hint_range(0.0, 0.08) = 0.012;
// The plugin's rivers carry UV2 = (depth to the bed in m, 1) and CUSTOM0.xy
// = the current (downstream direction x strength 0..1). Their look follows
// Waterways (Kasper Arnklit Frandsen, MIT): ripples that slide with the
// current, colour and clarity from how much water the eye looks through
// (depth texture), the bed seen through the shallows, a soft contact with
// the banks and broken foam along them. Other meshes (UV2.y = 0) keep the
// plain look below.
// Water depth (m) seen as deep: darkest colour, the bed no longer shows.
uniform float deep_water_depth : hint_range(0.1, 20.0) = 3.0;
// Depth (m) under which foam forms along the banks.
uniform float foam_width : hint_range(0.0, 2.0) = 0.35;
varying vec3 world_position;
varying vec2 water_depth;
varying vec2 water_flow;

// Flow-map scrolling: the ripples slide `flow` (texture units) over one
// cycle, in two phases half a cycle apart, each fading in and out (the
// weights, z, add up to 1), plus a jump so the repeats do not show.
vec3 flow_uvw(vec2 uv, vec2 flow, vec2 jump, float tiling, float time, float phase) {
	float progress = fract(time + phase);
	vec3 uvw;
	uvw.xy = (uv - flow * (progress - 0.5)) * tiling + phase + (time - progress) * jump;
	uvw.z = 1.0 - abs(1.0 - 2.0 * progress);
	return uvw;
}

// Rises fast, then flattens (Godot's ease() with a curve under 1).
float ease_out(float x, float curve) {
	return 1.0 - pow(1.0 - clamp(x, 0.0, 1.0), 1.0 / curve);
}

// View-space depth of the scene behind the water at `screen_uv`.
float scene_z(vec2 screen_uv, mat4 inv_projection) {
	float raw = textureLod(depth_texture, screen_uv, 0.0).r;
#if CURRENT_RENDERER == RENDERER_COMPATIBILITY
	vec3 ndc = vec3(screen_uv, raw) * 2.0 - 1.0;
#else
	vec3 ndc = vec3(screen_uv * 2.0 - 1.0, raw);
#endif
	vec4 view = inv_projection * vec4(ndc, 1.0);
	return view.z / view.w;
}

void vertex() {
	world_position = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	water_depth = UV2;
	water_flow = CUSTOM0.xy;
}

void fragment() {
	if (water_depth.y > 0.5) {
		// Current at mid-river in m/s: flow_speed x 30 (0.03 -> 0.9 m/s).
		float period = 1.5;
		float time = TIME / period;
		vec2 uv = world_position.xz * tile_scale;
		vec2 flow = water_flow * (flow_speed * 30.0 * period * tile_scale);
		vec3 uv_a = flow_uvw(uv, flow, vec2(0.24, 0.2083333), 1.0, time, 0.0);
		vec3 uv_b = flow_uvw(uv, flow, vec2(0.24, 0.2083333), 1.0, time, 0.5);
		vec3 ripples = vec3(0.5, 0.5, 1.0);
		float foam_noise = 0.5;
		if (use_normal_texture) {
			vec3 uv_c = flow_uvw(uv, flow, vec2(0.20, 0.25), 2.3, time, 0.0);
			vec3 uv_d = flow_uvw(uv, flow, vec2(0.20, 0.25), 2.3, time, 0.5);
			vec3 broad = texture(normal_texture, uv_a.xy).rgb * uv_a.z + texture(normal_texture, uv_b.xy).rgb * uv_b.z;
			vec3 fine = texture(normal_texture, uv_c.xy).rgb * uv_c.z + texture(normal_texture, uv_d.xy).rgb * uv_d.z;
			ripples = mix(broad, fine, 0.35);
			foam_noise = clamp(0.5 + (broad.r - 0.5) * 3.0 + (fine.g - 0.5) * 2.0, 0.0, 1.0);
			NORMAL_MAP = ripples;
			NORMAL_MAP_DEPTH = normal_strength;
		}
		// Water the eye looks through (m, along the view): colour and
		// clarity, so they change smoothly and with the viewing angle.
		float through = max(VERTEX.z - scene_z(SCREEN_UV, INV_PROJECTION_MATRIX), 0.0);
		vec3 shallow_color = min(water_color.rgb * vec3(1.2, 1.55, 1.35) + vec3(0.04, 0.1, 0.08), vec3(1.0));
		vec3 deep_color = water_color.rgb * 0.62;
		vec3 albedo = mix(shallow_color, deep_color, ease_out(through / deep_water_depth, 0.55));
		if (use_albedo_texture) {
			albedo *= texture(albedo_texture, uv_a.xy).rgb * uv_a.z + texture(albedo_texture, uv_b.xy).rgb * uv_b.z;
		}
		// The bed shows through shallow water (less when water_color is
		// more opaque) and fades out with depth.
		float see_through = (1.0 - ease_out(through / (deep_water_depth * 0.6), 0.3)) * (1.0 - water_color.a * 0.35);
		// Foam along the banks, broken up by the moving ripples.
		float shore = 1.0 - smoothstep(0.0, foam_width, water_depth.x);
		float foam = smoothstep(0.55, 0.75, shore * (0.55 + foam_noise * 0.9));
		// The bed, bent by the ripples (not where that would pick something
		// in front of the water), tinted by the water.
		vec2 refracted_uv = SCREEN_UV - (ripples.rg * 2.0 - 1.0) * refraction_strength * clamp(through, 0.0, 1.0);
		if (scene_z(refracted_uv, INV_PROJECTION_MATRIX) > VERTEX.z) {
			refracted_uv = SCREEN_UV;
		}
		vec3 bed = textureLod(screen_texture, refracted_uv, 0.0).rgb * mix(vec3(1.0), shallow_color * 1.4, 0.35);
		float show = see_through * (1.0 - foam);
		ALBEDO = mix(albedo, vec3(0.92, 0.95, 0.95), foam) * (1.0 - show);
		EMISSION = bed * show;
		ROUGHNESS = roughness_value;
		SPECULAR = 0.25;
		// Soft contact with the banks.
		ALPHA = clamp(through / 0.15, 0.0, 1.0);
	} else {
		vec2 flow = flow_direction * (TIME * flow_speed);
		vec2 water_uv = world_position.xz * tile_scale + flow;
		vec4 albedo_sample = vec4(1.0);
		if (use_albedo_texture) {
			albedo_sample = texture(albedo_texture, water_uv);
		}
		vec3 normal_sample = vec3(0.5, 0.5, 1.0);
		if (use_normal_texture) {
			normal_sample = texture(normal_texture, water_uv).rgb;
			NORMAL_MAP = normal_sample;
			NORMAL_MAP_DEPTH = normal_strength;
		}
		ALBEDO = water_color.rgb * albedo_sample.rgb;
		ROUGHNESS = roughness_value;
		SPECULAR = 0.85;
		float alpha_value = clamp(water_color.a * albedo_sample.a, 0.0, 1.0);
		if (refraction_strength > 0.0) {
			vec2 normal_offset = (normal_sample.rg * 2.0 - 1.0) * refraction_strength;
			vec3 refracted = textureLod(screen_texture, SCREEN_UV + normal_offset, roughness_value * 4.0).rgb;
			EMISSION += refracted * (1.0 - alpha_value) * 0.65;
		}
		ALPHA = alpha_value;
	}
}
