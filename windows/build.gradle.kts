import org.jetbrains.compose.desktop.application.dsl.TargetFormat
import java.util.Properties

plugins {
    kotlin("jvm") version "2.0.21"
    id("org.jetbrains.kotlin.plugin.compose") version "2.0.21"
    id("org.jetbrains.compose") version "1.7.3"
    kotlin("plugin.serialization") version "2.0.21"
    id("edu.sc.seis.launch4j") version "4.0.0"
}

group = "com.ytlite.player"
version = "1.0.0"

kotlin {
    jvmToolchain(17)
}

repositories {
    google()
    mavenCentral()
}

val windowsRuntime = configurations.create("windowsRuntime") {
    isCanBeResolved = true
    isCanBeConsumed = false
}

dependencies {
    implementation(compose.desktop.currentOs)
    implementation(compose.material3)
    implementation(compose.foundation)
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-swing:1.9.0")
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.7.3")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("com.microsoft.playwright:playwright:1.49.0")
    add("windowsRuntime", compose.desktop.windows_x64)
}

afterEvaluate {
    val runtime = configurations.getByName("runtimeClasspath")
    windowsRuntime.extendsFrom(runtime)
    runtime.attributes.keySet().forEach { attr ->
        @Suppress("UNCHECKED_CAST")
        val typed = attr as org.gradle.api.attributes.Attribute<Any>
        val value = runtime.attributes.getAttribute(typed)
        if (value != null) windowsRuntime.attributes.attribute(typed, value)
    }
}

val windowsUberJar = tasks.register<Jar>("windowsUberJar") {
    group = "distribution"
    description = "Fat jar with Windows Compose natives"
    archiveFileName.set("Mixtube.jar")
    destinationDirectory.set(layout.buildDirectory.dir("windows-app"))
    duplicatesStrategy = DuplicatesStrategy.EXCLUDE
    manifest {
        attributes["Main-Class"] = "mixtube.MainKt"
    }
    from(sourceSets.main.get().output)
    dependsOn(tasks.classes)
    from({
        windowsRuntime.resolve()
            .filter { it.isFile && it.extension == "jar" }
            .map { zipTree(it) }
    })
    exclude("META-INF/*.SF", "META-INF/*.DSA", "META-INF/*.RSA", "META-INF/LICENSE*", "META-INF/NOTICE*")
    exclude("libskiko-macos-*.dylib", "libskiko-macos-*.dylib.sha256")
}

launch4j {
    outfile.set("Mixtube.exe")
    mainClassName.set("mixtube.MainKt")
    setJarTask(windowsUberJar.get())
    productName.set("Mixtube")
    fileDescription.set("Mixtube")
    copyright.set("Mixtube")
    bundledJrePath.set("jre")
    jreMinVersion.set("17.0.0")
    requires64Bit.set(true)
    headerType.set("gui")
    chdir.set(".")
    copyConfigurable.set(emptyList<String>())
    classpath.set(emptySet())
}

val packageWindowsExe = tasks.register("packageWindowsExe") {
    group = "distribution"
    description = "Build a Windows exe plus a private JRE"
    dependsOn("createExe")
    doLast {
        val dist = layout.buildDirectory.dir("Mixtube-windows/Mixtube").get().asFile
        dist.deleteRecursively()
        dist.mkdirs()
        val exe = layout.buildDirectory.file("launch4j/Mixtube.exe").get().asFile
        if (!exe.isFile) error("Mixtube.exe was not created")
        exe.copyTo(dist.resolve("Mixtube.exe"), overwrite = true)
        val jar = layout.buildDirectory.file("windows-app/Mixtube.jar").get().asFile
        val wrappedJar = layout.buildDirectory.file("launch4j/Mixtube.jar").get().asFile
        if (wrappedJar.isFile) wrappedJar.copyTo(dist.resolve("Mixtube.jar"), overwrite = true)
        else if (jar.isFile && exe.length() < jar.length()) jar.copyTo(dist.resolve("Mixtube.jar"), overwrite = true)
        writePackagedSecrets(dist.resolve("secrets.properties.local"))

        val jreZip = layout.buildDirectory.file("windows-jre.zip").get().asFile
        if (!jreZip.isFile || jreZip.length() < 1_000_000) {
            val download = ProcessBuilder(
                "curl", "-fsSL", "-o", jreZip.absolutePath,
                "https://api.adoptium.net/v3/binary/latest/17/ga/windows/x64/jre/hotspot/normal/eclipse?project=jdk",
            ).inheritIO().start()
            if (download.waitFor() != 0) error("Windows JRE download failed")
        }
        val jreStage = layout.buildDirectory.dir("windows-jre-stage").get().asFile
        jreStage.deleteRecursively()
        copy {
            from(zipTree(jreZip))
            into(jreStage)
        }
        val extracted = jreStage.listFiles()?.firstOrNull { it.isDirectory }
            ?: error("Windows JRE archive did not contain a folder")
        extracted.copyRecursively(dist.resolve("jre"), overwrite = true)

        val zip = layout.buildDirectory.file("Mixtube-windows.zip").get().asFile
        ant.withGroovyBuilder {
            "zip"("destfile" to zip.absolutePath, "basedir" to dist.parentFile.absolutePath)
        }
        println("Windows package: ${zip.absolutePath}")
    }
}

fun writePackagedSecrets(target: File) {
    val source = listOf(
        file("secrets.properties.local"),
        rootProject.file("../ios/Config/Secrets.xcconfig.local"),
        rootProject.file("../local.properties"),
    ).firstOrNull { it.isFile }
    if (source == null) {
        println("Packaged secrets: not found")
        return
    }
    val props = Properties()
    source.inputStream().use { props.load(it) }
    fun decode(value: String) = value.replace("\$()", "").trim()
    val url = decode(props.getProperty("SUPABASE_URL").orEmpty()).trimEnd('/')
    val key = decode(props.getProperty("SUPABASE_ANON_KEY").orEmpty())
    if (url.isBlank() || key.isBlank()) {
        println("Packaged secrets: incomplete")
        return
    }
    target.writeText("SUPABASE_URL=$url\nSUPABASE_ANON_KEY=$key\n")
    println("Packaged secrets: configured")
}

compose.desktop {
    application {
        mainClass = "mixtube.MainKt"
        jvmArgs += listOf("-DPLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1")
        nativeDistributions {
            targetFormats(TargetFormat.Dmg, TargetFormat.Msi, TargetFormat.Exe)
            packageName = "Mixtube"
            packageVersion = "1.0.0"
            description = "Mixtube desktop"
            vendor = "Mixtube"
        }
    }
}
