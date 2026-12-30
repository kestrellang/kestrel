// Behavior checks for vecmath: vector arithmetic, every Mat4 builder against
// hand-worked points, composition order, determinant, inverse, and the
// clip-space conventions (right-handed, -Z forward, depth 0 to 1).

module vecmath_tests

import vecmath.(Vec2, Vec3, Vec4, Mat4, radians)

func check(name: String, got: String, want: String) {
    if got == want { print("PASS \(name)\n"); } else { print("FAIL \(name)\n  got  \(got)\n  want \(want)\n"); }
}

func checkBool(name: String, got: Bool, want: Bool) {
    check(name, "\(got)", "\(want)")
}

/// Equal up to Float32 rounding slack, for results that pass through sin,
/// cos or a divide.
func close(a: Float32, b: Float32) -> Bool { (a - b).abs() <= 0.00001 }

func checkFloat(name: String, got: Float32, want: Float32) {
    if close(got, want) { print("PASS \(name)\n"); } else { print("FAIL \(name)\n  got  \(got)\n  want \(want)\n"); }
}

func checkVec3(name: String, got: Vec3, want: Vec3) {
    let ok = close(got.x, want.x) and close(got.y, want.y) and close(got.z, want.z);
    if ok { print("PASS \(name)\n"); } else { print("FAIL \(name)\n  got  \(got.description)\n  want \(want.description)\n"); }
}

func checkVec4(name: String, got: Vec4, want: Vec4) {
    let ok = close(got.x, want.x) and close(got.y, want.y) and close(got.z, want.z) and close(got.w, want.w);
    if ok { print("PASS \(name)\n"); } else { print("FAIL \(name)\n  got  \(got.description)\n  want \(want.description)\n"); }
}

func checkMat4(name: String, got: Mat4, want: Mat4) {
    var ok = true;
    for row in 0..<4 {
        for column in 0..<4 {
            if not close(got.at(row: row, column: column), want.at(row: row, column: column)) { ok = false; }
        }
    }
    if ok { print("PASS \(name)\n"); } else { print("FAIL \(name)\n  got  \(got.description)\n  want \(want.description)\n"); }
}

func v3(x: Float32, y: Float32, z: Float32) -> Vec3 { Vec3(x: x, y: y, z: z) }

func vectors() {
    let a = v3(1.0, 2.0, 3.0);
    let b = v3(4.0, -5.0, 6.0);
    checkVec3("vec3 add", a + b, v3(5.0, -3.0, 9.0));
    checkVec3("vec3 subtract", a - b, v3(-3.0, 7.0, -3.0));
    checkVec3("vec3 times scalar", a * 2.0, v3(2.0, 4.0, 6.0));
    checkVec3("vec3 negate", -a, v3(-1.0, -2.0, -3.0));
    checkFloat("vec3 dot", a.dot(b), 12.0);
    checkVec3("cross x by y is z", Vec3.unitX.cross(Vec3.unitY), Vec3.unitZ);
    checkVec3("cross y by z is x", Vec3.unitY.cross(Vec3.unitZ), Vec3.unitX);
    checkVec3("cross z by x is y", Vec3.unitZ.cross(Vec3.unitX), Vec3.unitY);
    checkVec3("cross is anti-commutative", b.cross(a), -(a.cross(b)));
    checkFloat("vec3 length", v3(2.0, 3.0, 6.0).length, 7.0);
    checkFloat("vec3 lengthSquared", a.lengthSquared, 14.0);
    checkVec3("vec3 normalized", v3(0.0, 3.0, 4.0).normalized, v3(0.0, 0.6, 0.8));
    checkVec3("normalized zero stays zero", Vec3.zero.normalized, Vec3.zero);
    checkVec3("vec3 scaled(by:)", a.scaled(by: b), v3(4.0, -10.0, 18.0));
    checkVec3("vec3 lerp", a.lerp(to: b, t: 0.5), v3(2.5, -1.5, 4.5));
    checkVec3("vec3 splat", Vec3(splat: 2.0), v3(2.0, 2.0, 2.0));
    checkBool("vec3 equal", a == v3(1.0, 2.0, 3.0), true);
    checkBool("vec3 not equal", a == b, false);
    checkVec4("vec3 extended", a.extended(w: 1.0), Vec4(x: 1.0, y: 2.0, z: 3.0, w: 1.0));
    checkVec3("vec4 xyz", Vec4(x: 1.0, y: 2.0, z: 3.0, w: 4.0).xyz, a);

    let p = Vec2(x: 3.0, y: 4.0);
    checkFloat("vec2 length", p.length, 5.0);
    checkFloat("vec2 dot", p.dot(Vec2(x: -1.0, y: 2.0)), 5.0);
    checkBool("vec2 normalized", p.normalized == Vec2(x: 0.6, y: 0.8), true);
    checkBool("vec2 add", p + Vec2.one == Vec2(x: 4.0, y: 5.0), true);

    let q = Vec4(x: 1.0, y: 2.0, z: 2.0, w: 4.0);
    checkFloat("vec4 length", q.length, 5.0);
    checkVec4("vec4 lerp", Vec4.zero.lerp(to: q, t: 0.25), Vec4(x: 0.25, y: 0.5, z: 0.5, w: 1.0));
    checkVec4("vec4 normalized zero stays zero", Vec4.zero.normalized, Vec4.zero);
}

func builders() {
    let p = v3(1.0, 2.0, 3.0);
    checkVec3("identity keeps a point", Mat4.identity.transformPoint(p), p);
    checkVec3("translation moves a point", Mat4.translation(v3(10.0, 20.0, 30.0)).transformPoint(p), v3(11.0, 22.0, 33.0));
    checkVec3("translation leaves a direction", Mat4.translation(v3(10.0, 20.0, 30.0)).transformDirection(p), p);
    checkVec3("scaling", Mat4.scaling(v3(2.0, 3.0, 4.0)).transformPoint(p), v3(2.0, 6.0, 12.0));

    // A quarter turn is counter-clockwise looking down the axis at the origin.
    let quarter = radians(90.0);
    checkFloat("radians", radians(180.0), Float32.pi);
    checkVec3("rotationX turns y to z", Mat4.rotationX(quarter).transformPoint(Vec3.unitY), Vec3.unitZ);
    checkVec3("rotationY turns z to x", Mat4.rotationY(quarter).transformPoint(Vec3.unitZ), Vec3.unitX);
    checkVec3("rotationZ turns x to y", Mat4.rotationZ(quarter).transformPoint(Vec3.unitX), Vec3.unitY);
    checkMat4("rotation about x axis", Mat4.rotation(axis: Vec3.unitX, angle: 0.7), Mat4.rotationX(0.7));
    checkMat4("rotation about y axis", Mat4.rotation(axis: Vec3.unitY, angle: 0.7), Mat4.rotationY(0.7));
    checkMat4("rotation about z axis", Mat4.rotation(axis: v3(0.0, 0.0, 5.0), angle: 0.7), Mat4.rotationZ(0.7));
    // A third of a turn about (1, 1, 1) cycles the axes.
    checkVec3("rotation about a diagonal", Mat4.rotation(axis: Vec3.one, angle: radians(120.0)).transformPoint(Vec3.unitX), Vec3.unitY);
}

func composition() {
    let scale = Mat4.scaling(Vec3(splat: 2.0));
    let move = Mat4.translation(Vec3.unitX);
    // `a * b` applies `b` first.
    checkVec3("product applies right first", (move * scale).transformPoint(Vec3.unitX), v3(3.0, 0.0, 0.0));
    checkVec3("product the other way", (scale * move).transformPoint(Vec3.unitX), v3(4.0, 0.0, 0.0));
    checkVec4("matrix times vec4", move * Vec4(x: 1.0, y: 2.0, z: 3.0, w: 1.0), Vec4(x: 2.0, y: 2.0, z: 3.0, w: 1.0));
    checkMat4("identity is neutral", Mat4.identity * move, move);
    checkBool("matrix equal", move == Mat4.translation(Vec3.unitX), true);
    checkBool("matrix not equal", move == scale, false);
}

func entries() {
    let m = Mat4.translation(v3(5.0, 6.0, 7.0));
    // Column-major: translation is the last column.
    checkFloat("at row 0 column 3", m.at(row: 0, column: 3), 5.0);
    checkFloat("at row 2 column 3", m.at(row: 2, column: 3), 7.0);
    checkFloat("at row 3 column 3", m.at(row: 3, column: 3), 1.0);
    checkFloat("at row 3 column 0", m.at(row: 3, column: 0), 0.0);
    let t = m.transposed;
    checkFloat("transposed moves the column to a row", t.at(row: 3, column: 1), 6.0);
    checkMat4("transposed twice", t.transposed, m);
}

func inverses() {
    checkFloat("determinant of identity", Mat4.identity.determinant, 1.0);
    checkFloat("determinant of scaling", Mat4.scaling(v3(2.0, 3.0, 4.0)).determinant, 24.0);
    checkFloat("determinant of a rotation", Mat4.rotation(axis: v3(1.0, 2.0, 3.0), angle: 1.1).determinant, 1.0);
    checkFloat("determinant of a swap", Mat4(Vec4(x: 0.0, y: 1.0, z: 0.0, w: 0.0), Vec4(x: 1.0, y: 0.0, z: 0.0, w: 0.0),
                                             Vec4(x: 0.0, y: 0.0, z: 1.0, w: 0.0), Vec4(x: 0.0, y: 0.0, z: 0.0, w: 1.0)).determinant, -1.0);

    let m = Mat4.translation(v3(1.0, -2.0, 3.0)) * Mat4.rotation(axis: v3(1.0, 1.0, 0.0), angle: 0.8) * Mat4.scaling(v3(2.0, 0.5, 4.0));
    match m.inverse {
        .Some(inv) => {
            checkMat4("inverse times matrix", inv * m, Mat4.identity);
            checkMat4("matrix times inverse", m * inv, Mat4.identity);
            checkVec3("inverse undoes a point", inv.transformPoint(m.transformPoint(v3(3.0, 1.0, -2.0))), v3(3.0, 1.0, -2.0));
        }
        .None => check("inverse of an invertible matrix", "None", "Some")
    }
    match Mat4.translation(v3(4.0, 5.0, 6.0)).inverse {
        .Some(inv) => checkMat4("inverse of a translation", inv, Mat4.translation(v3(-4.0, -5.0, -6.0))),
        .None => check("inverse of a translation", "None", "Some")
    }
    let flat = Mat4.scaling(v3(1.0, 0.0, 1.0));
    let singular = match flat.inverse { .Some(_) => false, .None => true };
    checkBool("singular has no inverse", singular, true);
}

func projections() {
    // 90 degrees vertical, square: the frustum edge at depth d is at x = d.
    let p = Mat4.perspective(fovY: radians(90.0), aspect: 1.0, near: 1.0, far: 10.0);
    checkVec3("perspective near plane is depth 0", p.transformPoint(v3(0.0, 0.0, -1.0)), v3(0.0, 0.0, 0.0));
    checkVec3("perspective far plane is depth 1", p.transformPoint(v3(0.0, 0.0, -10.0)), v3(0.0, 0.0, 1.0));
    checkVec3("perspective frustum corner", p.transformPoint(v3(5.0, -5.0, -5.0)), v3(1.0, -1.0, 0.8888889));
    let wide = Mat4.perspective(fovY: radians(90.0), aspect: 2.0, near: 1.0, far: 10.0);
    checkVec3("perspective aspect narrows x", wide.transformPoint(v3(2.0, 1.0, -1.0)), v3(1.0, 1.0, 0.0));

    let o = Mat4.orthographic(left: -2.0, right: 2.0, bottom: -1.0, top: 1.0, near: 1.0, far: 5.0);
    checkVec3("orthographic near corner", o.transformPoint(v3(2.0, 1.0, -1.0)), v3(1.0, 1.0, 0.0));
    checkVec3("orthographic far corner", o.transformPoint(v3(-2.0, -1.0, -5.0)), v3(-1.0, -1.0, 1.0));
    checkVec3("orthographic center", o.transformPoint(v3(0.0, 0.0, -3.0)), v3(0.0, 0.0, 0.5));
}

func views() {
    let front = Mat4.lookAt(eye: v3(0.0, 0.0, 5.0), target: Vec3.zero, up: Vec3.unitY);
    checkVec3("lookAt puts the target ahead", front.transformPoint(Vec3.zero), v3(0.0, 0.0, -5.0));
    checkVec3("lookAt puts the eye at the origin", front.transformPoint(v3(0.0, 0.0, 5.0)), Vec3.zero);
    checkVec3("lookAt keeps up", front.transformPoint(v3(0.0, 1.0, 0.0)), v3(0.0, 1.0, -5.0));

    // From +X looking at the origin, the camera's right is world -Z.
    let side = Mat4.lookAt(eye: v3(5.0, 0.0, 0.0), target: Vec3.zero, up: Vec3.unitY);
    checkVec3("lookAt from the side, ahead", side.transformPoint(Vec3.zero), v3(0.0, 0.0, -5.0));
    checkVec3("lookAt from the side, right", side.transformPoint(v3(0.0, 0.0, -1.0)), v3(1.0, 0.0, -5.0));
    checkFloat("lookAt is rigid", side.determinant, 1.0);
}

@main
func main() {
    vectors();
    builders();
    composition();
    entries();
    inverses();
    projections();
    views();
}
