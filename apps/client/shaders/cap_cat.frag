#version 460 core
#include <flutter/runtime_effect.glsl>

uniform vec2 size;
uniform float yaw;
uniform float pitch;
uniform float blink;
uniform float hop;
uniform float tilt;
uniform float species;
uniform float paw;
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

void turnHead(inout vec3 ro, inout vec3 rd, float height) {
    ro.y -= height;
    ro.xy = rotate2(-tilt)*ro.xy;
    ro.yz = rotate2(-pitch)*ro.yz;
    rd.yz = rotate2(-pitch)*rd.yz;
    ro.xz = rotate2(yaw)*ro.xz;
    rd.xz = rotate2(yaw)*rd.xz;
}

void cat(inout Hit h, vec3 ro, vec3 rd) {
    // Seated body, bib, forelegs and white paws.
    float shade = 1. - .42*smoothstep(-.71, -.27, ro.y);
    oval(h,ro,rd,vec3(0.,-.54,-.17),vec3(.695,.59,.56),fur*shade,.025);
    oval(h,ro,rd,vec3(0.,-.725,.12),vec3(.372,.395,.29),cream*.91*shade,.02);
    for (int i=0; i<2; ++i) {
        float s = float(i)*2.-1.;
        float lift = max(0.,s*paw);
        oval(h,ro,rd,vec3(s*(.47+.07*lift),-.658+.17*lift,.18+.22*lift),vec3(.188,.37,.206),fur*shade,.04);
        oval(h,ro,rd,vec3(s*(.425+.19*lift),-1.002+.55*lift,.272+.38*lift),vec3(.226,.13+.075*lift,.204),cream,.03);
    }

    turnHead(ro,rd,.205);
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
}

const vec3 rose = vec3(1.,.49,.52);
const vec3 mint = vec3(.08,.73,.65);

void beadEye(inout Hit h, vec3 ro, vec3 rd, vec3 eye, float radius) {
    float open = 1. - .9*blink;
    oval(h,ro,rd,eye,vec3(radius,1.32*radius*open,.09),ink,.16);
    if (blink < .82) {
        oval(h,ro,rd,eye+vec3(-.029,.047*open,.083),vec3(.037,.039*open,.016),vec3(1.),.3);
    }
}

void mousePet(inout Hit h, vec3 ro, vec3 rd) {
    vec3 coat = vec3(.63,.61,.87);
    // A curled tail tucked behind the haunch.
    vec2 q = ro.xy - vec2(-.68,-.72);
    float d = length(q) - .31;
    if (abs(d) < .046 && (q.x < 0. || q.y < 0.)) {
        h.depth = 3.16;
        h.color = light(vec3(normalize(q)*d/.046,sqrt(1.-d*d/(.046*.046))),rd,rose,.08);
    }
    oval(h,ro,rd,vec3(-.68,-.41,-.16),vec3(.047),rose,.08);
    oval(h,ro,rd,vec3(0.,-.66,-.08),vec3(.49,.46,.43),coat*.85,.05);
    oval(h,ro,rd,vec3(0.,-.77,.21),vec3(.31,.32,.22),cream,.03);
    for (int i=0; i<2; ++i) {
        float s = float(i)*2.-1.;
        float lift = max(0.,s*paw);
        oval(h,ro,rd,vec3(s*.31,-1.02,.21),vec3(.23,.115,.18),rose,.06);
        oval(h,ro,rd,vec3(s*(.38+.15*lift),-.64+.18*lift,.24),vec3(.15,.21,.17),coat,.04);
        oval(h,ro,rd,vec3(s*(.36+.3*lift),-.755+.46*lift,.4+.23*lift),vec3(.14,.13,.12),cream,.04);
        oval(h,ro,rd,vec3(s*.135,-.51,.49),vec3(.16,.128,.093),mint,.15);
    }
    oval(h,ro,rd,vec3(0.,-.51,.56),vec3(.097),mint*.8,.17);
    turnHead(ro,rd,.14);
    oval(h,ro,rd,vec3(0.),vec3(.64,.591,.56),coat,.055);
    for (int i=0; i<2; ++i) {
        float s = float(i)*2.-1.;
        vec3 ear = vec3(s*.605,.424+.058*hop,-.09);
        oval(h,ro,rd,ear,vec3(.45,.46,.205),coat,.05);
        oval(h,ro,rd,ear+vec3(0.,0.,.09),vec3(.35,.355,.157),rose,.055);
        beadEye(h,ro,rd,vec3(s*.237,.051,.506),.114);
        oval(h,ro,rd,vec3(s*.403,-.146,.394),vec3(.115,.069,.055),rose,.04);
        oval(h,ro,rd,vec3(s*.062,-.374,.572),vec3(.061,.103,.049),vec3(1.),.075);
        oval(h,ro,rd,vec3(s*.124,-.242,.51),vec3(.214,.148,.176),cream,.04);
    }
    oval(h,ro,rd,vec3(0.,-.134,.681),vec3(.121,.09,.099),vec3(.48,.19,.3),.38);
}

void bulldog(inout Hit h, vec3 ro, vec3 rd) {
    vec3 biscuit = vec3(.91,.56,.28);
    vec3 cocoa = vec3(.41,.205,.14);
    oval(h,ro,rd,vec3(0.,-.63,-.14),vec3(.79,.5,.55),biscuit*.78,.03);
    oval(h,ro,rd,vec3(0.,-.72,.17),vec3(.47,.404,.27),cream*.91,.05);
    oval(h,ro,rd,vec3(0.,-.555,.16),vec3(.67,.16,.47),mint,.09);
    oval(h,ro,rd,vec3(0.,-.74,.61),vec3(.133,.143,.06),vec3(1.,.68,.09),.42);
    for (int i=0; i<2; ++i) {
        float s = float(i)*2.-1.;
        float lift = max(0.,s*paw);
        oval(h,ro,rd,vec3(s*(.49+.08*lift),-.755+.14*lift,.28),vec3(.23,.316,.25),biscuit,.035);
        oval(h,ro,rd,vec3(s*(.48+.19*lift),-.99+.53*lift,.414+.34*lift),vec3(.265,.148+.08*lift,.235),cream,.05);
    }
    turnHead(ro,rd,.20-.065*hop);
    // Paint the blaze directly on the forehead so it follows the skull.
    float bodyDepth = h.depth;
    oval(h,ro,rd,vec3(0.),vec3(.867,.735,.64),biscuit,.04);
    if (h.depth < bodyDepth) {
        vec3 face = ro + h.depth*rd;
        float width = .086 + .104*(1.-smoothstep(-.1,.32,face.y));
        float blaze = 1.-smoothstep(width-.01,width+.01,abs(face.x));
        h.color *= mix(vec3(1.),cream/biscuit,blaze);
    }
    oval(h,ro,rd,vec3(.378,.133,.418),vec3(.355,.369,.208),cocoa,.035);
    oval(h,ro,rd,vec3(0.,-.419,.586),vec3(.41,.188,.14),ink,.025);
    oval(h,ro,rd,vec3(0.,-.535-.08*hop,.698),vec3(.16,.152+.078*hop,.075),rose,.12);
    for (int i=0; i<2; ++i) {
        float s = float(i)*2.-1.;
        vec3 p = ro-vec3(s*.718,.424+.12*hop,.035);
        vec3 v = rd;
        p.xy = rotate2(-s*(.52+.51*hop))*p.xy;
        v.xy = rotate2(-s*(.52+.51*hop))*v.xy;
        oval(h,p,v,vec3(0.),vec3(.239,.371,.25),cocoa,.075);
        oval(h,ro,rd,vec3(s*.367,.315,.588),vec3(.126,.058,.062),biscuit,.055);
        beadEye(h,ro,rd,vec3(s*.347,.104,.609),.103);
        oval(h,ro,rd,vec3(s*.225,-.237,.578),vec3(.32,.26,.235),cream,.04);
        oval(h,ro,rd,vec3(s*.31,-.231,.801),vec3(.024),cocoa,.01);
        oval(h,ro,rd,vec3(s*.225,-.304,.804),vec3(.023),cocoa,.01);
    }
    oval(h,ro,rd,vec3(0.,-.083,.778),vec3(.224,.145,.127),ink,.29);
}

void main() {
    vec2 uv = (FlutterFragCoord().xy / size - .5) * vec2(2.56, -2.56);
    vec3 ro = vec3(uv * (1. + .08*hop), 3.);
    // Leave headroom for the tilted brim at the top of a jump.
    ro.y -= (species == 1. ? .155 : .22)*hop;
    vec3 rd = vec3(0., 0., -1.);
    Hit h = Hit(10., vec3(0.));
    if (species < .5) mousePet(h,ro,rd);
    else if (species < 1.5) cat(h,ro,rd);
    else bulldog(h,ro,rd);
    vec2 ground = (uv - vec2(0.,-1.092)) / vec2(.82,.13);
    float shadow = .44 * max(0., 1. - dot(ground,ground)) * (1. - .6*hop);
    fragColor = h.depth < 10. ? vec4(h.color, 1.) : vec4(0.,0.,0.,shadow);
}
