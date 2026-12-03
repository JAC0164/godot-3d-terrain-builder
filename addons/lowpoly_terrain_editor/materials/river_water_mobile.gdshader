// River water without screen-texture refraction (no screen copy pass).
// Cheaper on mobile GPUs and the Compatibility renderer. Same look as
// river_water.gdshader with Refraction Strength = 0; the plugin's rivers
// take their colour and clarity from the depth stored in the mesh (no
// depth texture) and their ripples use one scale instead of two, and
// Lambert diffuse instead of Burley (cheaper per pixel, the same look on
// water this smooth and see-through).
shader_type spatial;
render_mode blend_mix, depth_draw_always, cull_back, diffuse_lambert, specular_schlick_ggx;

uniform vec4 water_color : source_color = vec4(0.12, 0.38, 0.55, 0.72);
uniform sampler2D albedo_texture : source_color, filter_linear_mipmap, repeat_enable;
uniform bool use_albedo_texture = false;
uniform sampler2D normal_texture : hint_normal, filter_linear_mipmap, repeat_enable;
uniform bool use_normal_texture = false;
uniform float tile_scale = 0.1666667;
uniform float flow_speed = 0.03;
uniform vec2 flow_direction = vec2(0.845, 0.533);
uniform float roughness_value : hint_range(0.0, 1.0) = 0.18;
uniform float normal_strength : hint_range(0.0, 4.0) = 0.8;
// See river_water.gdshader: UV2 = (depth to the bed in m, 1), CUSTOM0.xy =
// the current, for the plugin's rivers (Waterways-like look).
uniform float deep_water_depth : hint_range(0.1, 20.0) = 3.0;
uniform float foam_width : hint_range(0.0, 2.0) = 0.35;
varying vec3 world_position;
varying vec2 water_depth;
varying vec2 water_flow;

vec3 flow_uvw(vec2 uv, vec2 flow, vec2 jump, float tiling, float time, float phase) {
	float progress = fract(time + phase);
	vec3 uvw;
	uvw.xy = (uv - flow * (progress - 0.5)) * tiling + phase + (time - progress) * jump;
	uvw.z = 1.0 - abs(1.0 - 2.0 * progress);
	return uvw;
}

float ease_out(float x, float curve) {
	return 1.0 - pow(1.0 - clamp(x, 0.0, 1.0), 1.0 / curve);
}

void vertex() {
	world_position = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	water_depth = UV2;
	water_flow = CUSTOM0.xy;
}

void fragment() {
	if (water_depth.y > 0.5) {
		float period = 1.5;
		float time = TIME / period;
		vec2 uv = world_position.xz * tile_scale;
		vec2 flow = water_flow * (flow_speed * 30.0 * period * tile_scale);
		vec3 uv_a = flow_uvw(uv, flow, vec2(0.24, 0.2083333), 1.0, time, 0.0);
		vec3 uv_b = flow_uvw(uv, flow, vec2(0.24, 0.2083333), 1.0, time, 0.5);
		float foam_noise = 0.5;
		if (use_normal_texture) {
			vec3 ripples = texture(normal_texture, uv_a.xy).rgb * uv_a.z + texture(normal_texture, uv_b.xy).rgb * uv_b.z;
			foam_noise = clamp(0.5 + (ripples.r - 0.5) * 3.0 + (ripples.g - 0.5) * 2.0, 0.0, 1.0);
			NORMAL_MAP = ripples;
			NORMAL_MAP_DEPTH = normal_strength;
		}
		float depth = water_depth.x;
		vec3 shallow_color = min(water_color.rgb * vec3(1.2, 1.55, 1.35) + vec3(0.04, 0.1, 0.08), vec3(1.0));
		vec3 deep_color = water_color.rgb * 0.62;
		vec3 albedo = mix(shallow_color, deep_color, ease_out(depth / deep_water_depth, 0.55));
		if (use_albedo_texture) {
			albedo *= texture(albedo_texture, uv_a.xy).rgb * uv_a.z + texture(albedo_texture, uv_b.xy).rgb * uv_b.z;
		}
		// Clearer in the shallows (the bed shows through), opaque when deep.
		float alpha = mix(water_color.a * 0.75, 0.97, ease_out(depth / (deep_water_depth * 0.6), 0.3));
		float shore = 1.0 - smoothstep(0.0, foam_width, depth);
		float foam = smoothstep(0.55, 0.75, shore * (0.55 + foam_noise * 0.9));
		ALBEDO = mix(albedo, vec3(0.92, 0.95, 0.95), foam);
		ROUGHNESS = roughness_value;
		SPECULAR = 0.25;
		ALPHA = mix(alpha, 0.95, foam);
	} else {
		vec2 water_uv = world_position.xz * tile_scale + flow_direction * (TIME * flow_speed);
		vec4 albedo_sample = vec4(1.0);
		if (use_albedo_texture) {
			albedo_sample = texture(albedo_texture, water_uv);
		}
		if (use_normal_texture) {
			NORMAL_MAP = texture(normal_texture, water_uv).rgb;
			NORMAL_MAP_DEPTH = normal_strength;
		}
		ALBEDO = water_color.rgb * albedo_sample.rgb;
		ROUGHNESS = roughness_value;
		SPECULAR = 0.85;
		ALPHA = clamp(water_color.a * albedo_sample.a, 0.0, 1.0);
	}
}
