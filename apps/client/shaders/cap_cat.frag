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

// A rotated ellipsoid lets the eyebrows, folded ears and limbs move in 3D.
void slant(inout Hit h, vec3 ro, vec3 rd, vec3 c, vec3 r, float a, vec3 color) {
    ro -= c;
    ro.xy = rotate2(-a)*ro.xy;
    rd.xy = rotate2(-a)*rd.xy;
    oval(h,ro,rd,vec3(0.),r,color,.045);
}

const vec3 chestnut = vec3(.73,.365,.155);
const vec3 caramel = vec3(1.,.695,.405);
const vec3 shellPink = vec3(1.,.545,.43);

void mouseHead(inout Hit h, vec3 ro, vec3 rd) {
    oval(h,ro,rd,vec3(0.),vec3(.555,.528,.486),chestnut,.045);
    slant(h,ro,rd,vec3(-.045,.49,-.02),vec3(.099,.19,.095),.48,chestnut);
    slant(h,ro,rd,vec3(.084,.48,.002),vec3(.091,.151,.093),-.15,chestnut);
    float open = 1.-.96*blink;
    for(int i=0;i<2;++i) {
        float s = float(i)*2.-1.;
        vec3 ear = vec3(.614*s,.251+.045*hop,-.143);
        oval(h,ro,rd,ear,vec3(.463,.477,.19),chestnut*.85,.055);
        oval(h,ro,rd,ear+vec3(.022*s,.006,.078),vec3(.383,.397,.14),shellPink,.045);
        oval(h,ro,rd,ear+vec3(-.109*s,-.155,.153),vec3(.084,.124,.065),chestnut,.045);
        vec3 e = vec3(s*.148,.108,.436);
        slant(h,ro,rd,e,vec3(.136,.26*open+.012,.077),s*.13,ink);
        if(blink<.93) {
            slant(h,ro,rd,e+vec3(0.,0.,.01),vec3(.122,.25*open,.088),s*.13,cream);
            vec3 pupil=e+vec3(-s*.032+.032*yaw,-.062*open,.084);
            oval(h,ro,rd,pupil,vec3(.069,.136*open,.038),ink,.15);
            oval(h,ro,rd,pupil+vec3(-.021,.064*open,.034),vec3(.026,.03*open,.012),vec3(1.),.28);
        }
        slant(h,ro,rd,vec3(s*.189,.384,.312),vec3(.094,.018,.03),-.26*s,ink);
    }
    oval(h,ro,rd,vec3(0.,-.272,.326),vec3(.419,.25,.24),caramel,.03);
    oval(h,ro,rd,vec3(.012,-.265,.536),vec3(.244,.12+.025*hop,.05),vec3(.22,.064,.052),.01);
    oval(h,ro,rd,vec3(.009,-.348,.563),vec3(.104,.039,.016),shellPink,.045);
    for(int i=0;i<2;++i) {
        float s = float(i)*2.-1.;
        oval(h,ro,rd,vec3(s*.137,-.171,.492),vec3(.221,.152,.18),caramel,.035);
    }
    oval(h,ro,rd,vec3(0.,-.104,.674),vec3(.122,.079,.083),ink,.37);
    oval(h,ro,rd,vec3(-.032,-.075,.749),vec3(.03,.014,.012),cream,.1);
    float t=(ro.z-.565)/-rd.z;
    vec2 q=(ro+rd*t).xy;
    float x=abs(q.x)-.266;
    if(t<h.depth && x>0. && x<.46 &&
        min(abs(q.y+.14-.28*x+.36*x*x),abs(q.y+.20+.13*x+.38*x*x))<.014-.012*x) {
        h.depth=t;
        h.color=ink;
    }
}

void mousePet(inout Hit h, vec3 ro, vec3 rd) {
    // A slim, upturned tail behind the belly.
    float u=-ro.x-.26;
    float d=ro.y+.825-.194*sin(5.*u-.83);
    float w=.039-.034*u;
    if(u>0. && u<.78 && abs(d)<w) {
        h.depth=3.23;
        h.color=chestnut*(.76+.24*d/w);
    }
    oval(h,ro,rd,vec3(0.,-.542,-.04),vec3(.36,.474,.31),chestnut,.042);
    oval(h,ro,rd,vec3(-.015,-.552,.149),vec3(.27,.363,.154),caramel,.025);
    for(int i=0;i<2;++i) {
        float s=float(i)*2.-1.;
        float lift=max(0.,s*paw);
        slant(h,ro,rd,vec3(.324*s,-.437+.204*lift,-.08+.32*lift),vec3(.108,.25,.12),.29*s+.92*lift,chestnut*.92);
        oval(h,ro,rd,vec3(s*(.279+.38*lift),-.578+.422*lift,-.196+.58*lift),vec3(.126,.113,.104),chestnut,.05);
        oval(h,ro,rd,vec3(.154*s,-.94,0.),vec3(.123,.188,.151),chestnut,.03);
        oval(h,ro,rd,vec3(.239*s,-1.051,.097),vec3(.234,.104,.218),chestnut,.05);
    }
    turnHead(ro,rd,.385);
    mouseHead(h,ro,rd);
}

void bulldog(inout Hit h, vec3 ro, vec3 rd) {
    vec3 grey=vec3(.521,.481,.464);
    vec3 jaw=vec3(1.,.807,.532);
    vec3 bib=vec3(.91,.638,.522);
    // Wide shoulders taper to a narrow waist. Elbows angle out, fists on hips.
    oval(h,ro,rd,vec3(0.,-.352,-.08),vec3(.702,.464,.391),grey,.035);
    oval(h,ro,rd,vec3(0.,-.596,-.04),vec3(.437,.38,.294),grey,.025);
    oval(h,ro,rd,vec3(0.,-.443,.183),vec3(.312,.402,.183),bib,.035);
    for(int i=0;i<2;++i) {
        float s=float(i)*2.-1.;
        float lift=max(0.,s*paw);
        slant(h,ro,rd,vec3(s*.654,-.248+.055*lift,-.02),vec3(.39,.212,.25),-s*.402,grey);
        slant(h,ro,rd,vec3(s*(.736+.12*lift),-.469+.21*lift,.021+.21*lift),vec3(.307,.145,.162),s*(.76+.92*lift),grey);
        oval(h,ro,rd,vec3(s*(.556+.225*lift),-.602+.47*lift,.15+.321*lift),vec3(.177,.137,.133),grey,.04);
        slant(h,ro,rd,vec3(s*.221,-.875,-.061),vec3(.163,.22,.164),s*.33,grey*.89);
        oval(h,ro,rd,vec3(s*.311,-1.058,.05),vec3(.236,.103,.23),grey,.045);
        oval(h,ro,rd,vec3(s*.461,-1.08,.105),vec3(.118,.078,.186),grey,.04);
    }
    oval(h,ro,rd,vec3(0.,.014,.083),vec3(.555,.143,.464),vec3(.88,.05,.092),.09);
    for(int i=-2;i<=2;++i) {
        float x=float(i)*.218;
        oval(h,ro,rd,vec3(x,-.014,.548-.84*x*x),vec3(.045,.081,.055),vec3(1.,.735,.128),.33);
    }
    turnHead(ro,rd,.586-.05*hop);
    oval(h,ro,rd,vec3(0.),vec3(.54,.478,.469),grey,.035);
    oval(h,ro,rd,vec3(0.,-.237,.159),vec3(.616,.275,.444),jaw,.038);
    float open=1.-.95*blink;
    for(int i=0;i<2;++i) {
        float s=float(i)*2.-1.;
        slant(h,ro,rd,vec3(s*.432,.346,.0),vec3(.12,.23,.144),-s*.833,grey);
        slant(h,ro,rd,vec3(s*.474,.368,.086),vec3(.078,.146,.083),-s*.83,shellPink);
        slant(h,ro,rd,vec3(s*.591,.399+.084*hop,.05),vec3(.181,.083,.089),-s*.469,grey*.84);
        vec3 e=vec3(s*.123,.058,.447);
        oval(h,ro,rd,e,vec3(.118,.142*open+.014,.069),ink,.01);
        oval(h,ro,rd,e+vec3(0.,0.,.02),vec3(.11,.139*open,.06),cream,.08);
        vec3 iris=e+vec3(-s*.032+yaw*.039,-.014*open,.078);
        oval(h,ro,rd,iris,vec3(.053,.081*open,.028),ink,.13);
        oval(h,ro,rd,iris+vec3(-.019,.025*open,.027),vec3(.016,.017*open,.012),cream,.1);
        slant(h,ro,rd,vec3(s*.181,.195,.484),vec3(.235,.085,.082),s*.397,grey*.74);
        oval(h,ro,rd,vec3(s*.179,-.191,.53),vec3(.281,.163,.177),jaw,.04);
        slant(h,ro,rd,vec3(s*.358,-.31,.581),vec3(.045,.095,.044),s*.308,cream);
    }
    oval(h,ro,rd,vec3(0.,-.089,.685),vec3(.145,.091,.078),ink,.29);
    float t=(ro.z-.67)/-rd.z;
    vec2 q=(ro+t*rd).xy;
    if(t<h.depth && abs(q.x)<.376 && abs(q.y+.319+q.x*q.x*.32)<.022) {
        h.color=ink;
        h.depth=t;
    }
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
    else if (species < 2.5) bulldog(h,ro,rd);
    else {
        turnHead(ro,rd,-.06);
        mouseHead(h,ro,rd);
    }
    vec2 ground = (uv - vec2(0.,-1.092)) / vec2(.82,.13);
    float shadow = species > 2.5 ? 0. : .44 * max(0., 1. - dot(ground,ground)) * (1. - .6*hop);
    fragColor = h.depth < 10. ? vec4(h.color, 1.) : vec4(0.,0.,0.,shadow);
}
