#version 460 core
#include <flutter/runtime_effect.glsl>

uniform vec2 size;
uniform float yaw;
uniform float pitch;
uniform float blink;
uniform float hop;
uniform float tilt;
out vec4 fragColor;

// Orthographic rays in model space. Only the fluted crown needs marching.
const vec3 fur = vec3(.36, .48, .58);
const vec3 cream = vec3(1., .965, .88);
const vec3 ink = vec3(.075, .06, .10);
mat2 rotate2(float a) {
    return mat2(cos(a), sin(a), -sin(a), cos(a));
}

struct Hit {
    float depth;
    vec3 color;
};

vec3 light(vec3 n, vec3 ray, vec3 albedo, float gloss) {
    vec3 key = normalize(vec3(-.55, .85, .65));
    float wrap = max(0., .28 + .72 * dot(n, key));
    float rim = pow(max(0., 1. + dot(n, ray)), 3.);
    float shine = pow(max(0., dot(n, normalize(key - ray))), 36.);
    return albedo * (vec3(.53, .56, .64) + vec3(.68, .61, .53) * wrap)
        + gloss * shine + rim * vec3(.21, .25, .28);
}

void oval(inout Hit h, vec3 ro, vec3 rd, vec3 center, vec3 radii, vec3 color, float gloss) {
    vec3 p = (ro - center) / radii;
    vec3 v = rd / radii;
    float a = dot(v, v);
    float b = dot(p, v);
    float det = b*b - a*(dot(p, p)-1.);
    if (det > 0.) {
        float t = (-b - sqrt(det)) / a;
        if (t < h.depth) {
            h.depth = t;
            h.color = light(normalize((p + t*v) / radii), rd, color, gloss);
        }
    }
}

// Rounded bottle cap. The folds widen toward the scalloped lower edge.
float crown(vec3 p) {
    float fold = .5 + .5*cos(18.*atan(p.x, p.z + .00001));
    float skirt = 1. - smoothstep(.36, .68, p.y);
    float r = .62 + skirt*(.062 + .096*fold);
    vec2 d = vec2(length(p.xz) - r, abs(p.y - .59) - .19 - .036*fold*skirt);
    return min(max(d.x, d.y), 0.) + length(max(d, 0.)) - .074;
}

void cap(inout Hit h, vec3 ro, vec3 rd) {
    float t = (ro.z - .86) / -rd.z;
    // Enter through the flat top first, even at a grazing angle.
    if (rd.y < -.0001) t = max(t, (.854 - ro.y) / rd.y);
    if (rd.y > .0001) t = max(t, (.28 - ro.y) / rd.y);
    for (int i = 0; i < 36; ++i) {
        vec3 p = ro + rd*t;
        if (t > h.depth || p.z < -.86 ||
            (p.y < .26 && rd.y <= 0.) || (p.y > .89 && rd.y >= 0.)) break;
        float d = crown(p);
        if (d < .002) {
            vec2 e = vec2(.004, 0.);
            vec3 n = normalize(vec3(crown(p+e.xyy)-crown(p-e.xyy),
                                    crown(p+e.yxy)-crown(p-e.yxy),
                                    crown(p+e.yyx)-crown(p-e.yyx)));
            vec3 red = mix(vec3(.84,.225,.102), vec3(1.,.49,.26), smoothstep(.27,.88,p.y));
            // Slightly darken the recessed folds and the underside.
            red *= .9 + .1*smoothstep(.7,.81,length(p.xz)) + .1*smoothstep(.52,.82,p.y);
            h.color = light(n, rd, red, .19);
            h.depth = t;
            break;
        }
        t += d * .78;
    }
}

void main() {
    vec2 uv = (FlutterFragCoord().xy / size - .5) * vec2(2.56, -2.56);
    vec3 ro = vec3(uv * (1. + .10*hop), 3.);
    ro.y -= .13*hop;
    vec3 rd = vec3(0., 0., -1.);
    Hit h = Hit(10., vec3(0.));

    // Seated body, bib, forelegs and white paws.
    float shade = 1. - .42*smoothstep(-.71, -.27, ro.y);
    oval(h,ro,rd,vec3(0.,-.54,-.17),vec3(.695,.59,.56),fur*shade,.025);
    oval(h,ro,rd,vec3(0.,-.725,.12),vec3(.372,.395,.29),cream*.91*shade,.02);
    for (int i=0; i<2; ++i) {
        float s = float(i)*2.-1.;
        oval(h,ro,rd,vec3(s*.47,-.658,.18),vec3(.188,.37,.206),fur*shade,.04);
        oval(h,ro,rd,vec3(s*.425,-1.002,.272),vec3(.226,.13,.204),cream,.03);
    }

    ro.y -= .205;
    ro.xy = rotate2(-tilt)*ro.xy;
    ro.yz = rotate2(-pitch)*ro.yz;
    rd.yz = rotate2(-pitch)*rd.yz;
    ro.xz = rotate2(yaw)*ro.xz;
    rd.xz = rotate2(yaw)*rd.xz;
    oval(h,ro,rd,vec3(0.),vec3(.79,.684,.68),fur,.055);
    vec3 face = ro + h.depth*rd;
    if (face.z > .05) {
        h.color *= 1. - .36*smoothstep(.11,.38,face.y);
        h.color *= .74 + .26*smoothstep(.33,.5,length(face.xy - vec2(0.,-.27)));
    }

    // Yellow eyes with inset pupils, highlights and blinking lids.
    for (int i=0; i<2; ++i) {
        float s = float(i)*2.-1.;
        vec3 eye = vec3(s*.175,.112,.602);
        float open = 1. - .99*blink;
        oval(h,ro,rd,eye,vec3(.184,.304*open+.021,.143),ink,.025);
        if (blink > .88) continue;
        oval(h,ro,rd,eye+vec3(0.,0.,.026),vec3(.164,.296*open,.128),vec3(1.,.93,.375),.2);
        vec3 iris = eye + vec3(-s*.081+yaw*.09,-.039*open,.133);
        oval(h,ro,rd,iris,vec3(.095,.16*open,.046),vec3(.27,.47,.24),.08);
        oval(h,ro,rd,iris+vec3(0.,0.,.022),vec3(.076,.137*open,.036),ink,.07);
        oval(h,ro,rd,iris+vec3(-.023,.061*open,.057),vec3(.028,.033*open,.012),cream,.28);
    }
    oval(h,ro,rd,vec3(0.,-.295,.584),vec3(.38,.305,.215),cream,.02);
    oval(h,ro,rd,vec3(0.,-.424,.771),vec3(.088,.069,.03),ink,.01);
    oval(h,ro,rd,vec3(0.,-.463,.786),vec3(.061,.026,.019),vec3(.95,.455,.41),.01);
    for (int i=0; i<2; ++i) {
        float s = float(i)*2.-1.;
        oval(h,ro,rd,vec3(s*.145,-.236,.697),vec3(.219,.174,.131),cream,.025);
        oval(h,ro,rd,vec3(s*.047,-.118,.802),vec3(.105,.066,.071),ink,.23);
    }
    oval(h,ro,rd,vec3(0.,-.156,.807),vec3(.099,.077,.076),ink,.2);

    // Curved whiskers anchored just behind the cheeks.
    float t = (ro.z - .707) / -rd.z;
    vec2 q = (ro+t*rd).xy;
    float x = abs(q.x) - .31;
    if (x > 0. && x < .57 && t < h.depth) {
        float w = min(abs(q.y+.203-.105*x+.33*x*x), abs(q.y+.261+.22*x+.33*x*x));
        if (w < .018-.014*x) {
            h.color = ink;
            h.depth = t;
        }
    }
    cap(h,ro,rd);
    vec2 ground = (uv - vec2(0.,-1.092)) / vec2(.82,.13);
    float shadow = .44 * max(0., 1. - dot(ground,ground)) * (1. - .6*hop);
    fragColor = h.depth < 10. ? vec4(h.color, 1.) : vec4(0.,0.,0.,shadow);
}
