package com.oscuru.app

import android.content.Context
import android.content.Intent
import androidx.core.content.FileProvider
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Bundle
import android.provider.OpenableColumns
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.outlined.PhotoCamera
import androidx.compose.material.icons.outlined.SaveAlt
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.AssistChip
import androidx.compose.material3.Button
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Card
import androidx.compose.material3.CenterAlignedTopAppBar
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExtendedFloatingActionButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LargeTopAppBar
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.SuggestionChip
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.draw.clip
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

class MainActivity : ComponentActivity() {
    /** Asks for the camera, for RawCamera: what the person answered goes back to it. */
    private var answer: ((Boolean) -> Unit)? = null
    private val cameraAccess = registerForActivityResult(ActivityResultContracts.RequestPermission()) { allowed ->
        answer?.invoke(allowed)
        answer = null
    }

    override fun onResume() {
        super.onResume()
        Host.activity = this
    }

    override fun onPause() {
        super.onPause()
        if (Host.activity === this) Host.activity = null
    }

    /** In the background, where Android ends the apps that keep most: keep only what is open. */
    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (level >= android.content.ComponentCallbacks2.TRIM_MEMORY_BACKGROUND) Oscuru.letGo()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Host.activity = this
        RawCamera.ask = { done ->
            answer = done
            cameraAccess.launch(android.Manifest.permission.CAMERA)
        }
        enableEdgeToEdge()
        setContent {
            val context = LocalContext.current
            MaterialTheme(colorScheme = dynamicDarkColorScheme(context)) {
                Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
                    var ready by remember { mutableStateOf(false) }
                    LaunchedEffect(Unit) {
                        val resources = withContext(Dispatchers.IO) { unpackResources(context) }
                        val masks = withContext(Dispatchers.IO) { Masks.prepare(context) }
                        Oscuru.start(context, File(context.filesDir, "oscuru"), resources, masks)
                        ready = true
                    }
                    val tree = Oscuru.tree
                    if (!ready || tree == null) {
                        Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
                    } else {
                        App(tree, File(context.filesDir, "oscuru"))
                    }
                }
            }
        }
    }
}

/** The package's files (camera colour library, kernels), from the app's assets to files Swift reads. */
private fun unpackResources(context: Context): File {
    val out = File(context.filesDir, "resources")
    val stamp = File(out, ".installed")
    val installed = context.packageManager.getPackageInfo(context.packageName, 0).lastUpdateTime.toString()
    if (stamp.exists() && stamp.readText() == installed) return out
    out.deleteRecursively()
    fun copy(path: String) {
        val children = context.assets.list(path) ?: emptyArray()
        if (children.isEmpty()) {
            val target = File(out, path.removePrefix("oscuru/"))
            target.parentFile?.mkdirs()
            context.assets.open(path).use { input -> target.outputStream().use { input.copyTo(it) } }
        } else {
            children.forEach { copy("$path/$it") }
        }
    }
    copy("oscuru")
    stamp.writeText(installed)
    return out
}

@Composable
private fun App(tree: Screen, root: File) {
    val scope = rememberCoroutineScope()
    val focus = tree.chain.last()
    val photo = tree.find("photo")
    Box(Modifier.fillMaxSize()) {
        if (photo != null) {
            PhotoScreen(tree, photo, root)
        } else {
            HomeScreen(tree.find("home") ?: tree, root)
        }
        // The camera, over everything.
        tree.find("camera")?.let { CameraScreen(it, root) }
        // A request of the platform's (a picker): the system's own screen answers it.
        if (focus.name == "request") PlatformRequest(focus)
    }
    BackHandler(enabled = tree.takes("back")) { scope.launch { Oscuru.act("back") } }
    BackHandler(enabled = tree.takes("closeCamera")) { scope.launch { Oscuru.act("closeCamera") } }
}

// MARK: Home

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun HomeScreen(home: Screen, root: File) {
    val scope = rememberCoroutineScope()
    val photos = home.state.optJSONArray("photos").objects()
    val styles = home.state.optJSONArray("styles").objects()
    val behavior = TopAppBarDefaults.exitUntilCollapsedScrollBehavior()
    Scaffold(
        topBar = {
            LargeTopAppBar(
                title = { Text("Oscuru") },
                actions = {
                    if (home.takes("openCamera")) {
                        IconButton(onClick = { scope.launch { Oscuru.act("openCamera") } }) {
                            Icon(Icons.Outlined.PhotoCamera, contentDescription = "Camera")
                        }
                    }
                },
                scrollBehavior = behavior,
            )
        },
        floatingActionButton = {
            if (home.takes("addFromFiles")) {
                ExtendedFloatingActionButton(
                    onClick = { scope.launch { Oscuru.act("addFromFiles") } },
                    icon = { Icon(Icons.Filled.Add, contentDescription = null) },
                    text = { Text("Add photos") },
                )
            }
        },
    ) { padding ->
        Column(Modifier.padding(padding)) {
            if (home.state.optBoolean("busy")) LinearProgressIndicator(Modifier.fillMaxWidth())
            if (photos.isEmpty() && styles.isEmpty()) {
                Box(Modifier.fillMaxSize().padding(32.dp), contentAlignment = Alignment.Center) {
                    Text(
                        "Add a photo and tell Oscuru how you want it to look.",
                        style = MaterialTheme.typography.bodyLarge,
                        textAlign = TextAlign.Center,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            } else {
                LazyVerticalGrid(
                    columns = GridCells.Adaptive(112.dp),
                    contentPadding = PaddingValues(2.dp),
                    horizontalArrangement = Arrangement.spacedBy(2.dp),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    if (styles.isNotEmpty()) {
                        item(span = { GridItemSpan(maxLineSpan) }) {
                            LazyRow(contentPadding = PaddingValues(12.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                items(styles) { style ->
                                    AssistChip(
                                        onClick = { scope.launch { Oscuru.act("useStyle", JSONObject().put("id", style.getString("id"))) } },
                                        label = { Text(style.getString("name")) },
                                    )
                                }
                            }
                        }
                    }
                    items(photos, key = { it.getString("id") }) { photo ->
                        Thumbnail(File(root, "library/photos/${photo.getString("id")}/thumb.jpg"), photo) {
                            scope.launch { Oscuru.act("open", JSONObject().put("id", photo.getString("id"))) }
                        }
                    }
                }
            }
        }
    }
    home.state.optString("problem").takeIf { it.isNotEmpty() && !home.state.isNull("problem") }?.let { problem ->
        AlertDialog(
            onDismissRequest = { scope.launch { Oscuru.act("dismissProblem") } },
            confirmButton = { TextButton(onClick = { scope.launch { Oscuru.act("dismissProblem") } }) { Text("OK") } },
            title = { Text("Couldn't add the photo") },
            text = { Text(problem) },
        )
    }
}

@Composable
private fun Thumbnail(file: File, photo: JSONObject, open: () -> Unit) {
    // Read again whenever the photo's record changes (an edit redraws its thumbnail).
    var image by remember(photo.toString(), file.lastModified()) { mutableStateOf<ImageBitmap?>(null) }
    LaunchedEffect(photo.toString(), file.lastModified()) {
        image = withContext(Dispatchers.IO) { BitmapFactory.decodeFile(file.path)?.asImageBitmap() }
    }
    Box(Modifier.aspectRatio(1f).clickable(onClick = open), contentAlignment = Alignment.Center) {
        image?.let { Image(it, contentDescription = photo.getString("name"), contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize()) }
            ?: Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.surfaceVariant) {}
        if (photo.optBoolean("working")) CircularProgressIndicator(Modifier.size(28.dp))
    }
}

// MARK: A photo and its conversation

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun PhotoScreen(tree: Screen, photo: Screen, root: File) {
    val scope = rememberCoroutineScope()
    val conversation = tree.find("conversation")
    // The library's thumbnail of the photo as it is now, shown at once while its picture is drawn.
    val id = photo.state.optString("id")
    var thumbnail by remember(id) { mutableStateOf<ImageBitmap?>(null) }
    LaunchedEffect(id) {
        thumbnail = withContext(Dispatchers.IO) { BitmapFactory.decodeFile(File(root, "library/photos/$id/thumb.jpg").path)?.asImageBitmap() }
    }
    val snackbars = remember { SnackbarHostState() }
    val saved = photo.state.optInt("saved")
    var savedBefore by remember { mutableStateOf(saved) }
    LaunchedEffect(saved) {
        if (saved > savedBefore) snackbars.showSnackbar("Saved to Pictures › Oscuru")
        savedBefore = saved
    }
    LaunchedEffect(photo.state.optString("exportProblem")) {
        if (!photo.state.isNull("exportProblem")) snackbars.showSnackbar(photo.state.optString("exportProblem"))
    }
    Scaffold(
        snackbarHost = { SnackbarHost(snackbars) },
        topBar = {
            CenterAlignedTopAppBar(
                title = { Text(photo.state.optString("title")) },
                navigationIcon = {
                    IconButton(onClick = { scope.launch { Oscuru.act("back") } }) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "Back")
                    }
                },
                actions = {
                    if (photo.takes("save")) {
                        IconButton(onClick = { scope.launch { Oscuru.act("save") } }) { Icon(Icons.Outlined.SaveAlt, contentDescription = "Save") }
                    }
                    if (photo.takes("share")) {
                        IconButton(onClick = { scope.launch { Oscuru.act("share", JSONObject().put("original", false)) } }) {
                            Icon(Icons.Filled.Share, contentDescription = "Share")
                        }
                    }
                },
            )
        },
        bottomBar = { if (conversation != null) Composer(conversation) },
    ) { padding ->
        conversation?.let { Overlays(tree, it) }
        Box(Modifier.padding(padding).fillMaxSize()) {
            if (photo.state.optBoolean("busy") && conversation != null) LinearProgressIndicator(Modifier.fillMaxWidth())
            when {
                conversation != null -> Thread(conversation, thumbnail)
                !photo.state.isNull("problem") ->
                    Text(photo.state.optString("problem"), Modifier.align(Alignment.Center).padding(32.dp), textAlign = TextAlign.Center)
                thumbnail != null -> Card(Modifier.padding(16.dp).fillMaxWidth(), shape = RoundedCornerShape(14.dp)) {
                    Image(thumbnail!!, contentDescription = null, contentScale = ContentScale.FillWidth, modifier = Modifier.fillMaxWidth())
                }
                else -> CircularProgressIndicator(Modifier.align(Alignment.Center))
            }
        }
    }
}

/** The conversation: the original, what was asked, what the assistant said, and each version it made. */
@Composable
private fun Thread(conversation: Screen, thumbnail: ImageBitmap?) {
    val turns = conversation.state.optJSONArray("turns").objects()
    // The photo as it is now: the last version shown, which the library's thumbnail stands in for until drawn.
    val current = turns.indexOfLast { (it.getString("kind") == "original" || it.optBoolean("edited")) && it.getString("status").let { s -> s != "working" && !s.startsWith("failed") } }
    val list = rememberLazyListState()
    val pictures = remember { mutableStateMapOf<String, ImageBitmap>() }
    LaunchedEffect(turns.size, conversation.state.optBoolean("working")) {
        if (turns.isNotEmpty()) list.animateScrollToItem(turns.size - 1)
    }
    LazyColumn(state = list, contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
        itemsIndexed(turns, key = { _, turn -> turn.getString("id") }) { index, turn ->
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                val kind = turn.getString("kind")
                if (kind == "instruction" || kind == "style") {
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                        Surface(shape = RoundedCornerShape(20.dp), color = MaterialTheme.colorScheme.primaryContainer) {
                            Text(turn.optString("text"), Modifier.padding(horizontal = 14.dp, vertical = 10.dp).widthIn(max = 280.dp))
                        }
                    }
                }
                turn.optJSONArray("messages").strings().forEach { message ->
                    Text(message, style = MaterialTheme.typography.bodyMedium)
                }
                val status = turn.getString("status")
                when {
                    status == "working" -> Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                        Text("Editing…", style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    status.startsWith("failed") -> Text(status, color = MaterialTheme.colorScheme.error)
                    // A turn that changed nothing has no version of its own to show.
                    kind != "original" && !turn.optBoolean("edited") -> {}
                    else -> Version(turn, kind, pictures, if (index == current) thumbnail else null)
                }
            }
        }
        // Sent, and not yet a turn of the conversation: shown as it goes.
        if (!conversation.state.isNull("sending")) {
            item {
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                    Surface(shape = RoundedCornerShape(20.dp), color = MaterialTheme.colorScheme.primaryContainer.copy(alpha = 0.6f)) {
                        Text(conversation.state.optString("sending"), Modifier.padding(horizontal = 14.dp, vertical = 10.dp).widthIn(max = 280.dp))
                    }
                }
            }
        }
    }
}

@Composable
private fun Version(turn: JSONObject, kind: String, pictures: MutableMap<String, ImageBitmap>, standIn: ImageBitmap?) {
    val id = turn.getString("id")
    LaunchedEffect(id) {
        if (pictures[id] == null) Oscuru.picture(id, 1400.0)?.let { pictures[id] = it.asImageBitmap() }
    }
    Card(shape = RoundedCornerShape(14.dp)) {
        val image = pictures[id] ?: standIn
        if (image != null) {
            Image(image, contentDescription = null, contentScale = ContentScale.FillWidth, modifier = Modifier.fillMaxWidth())
        } else {
            Box(Modifier.fillMaxWidth().height(320.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
        }
        if (kind == "original") {
            Text("Original", Modifier.padding(12.dp), style = MaterialTheme.typography.labelLarge)
        }
    }
}

@Composable
private fun Composer(conversation: Screen) {
    val scope = rememberCoroutineScope()
    var text by remember { mutableStateOf("") }
    val working = conversation.state.optBoolean("working")
    // No credit, or not signed in yet: the way to get some, where the instruction would go.
    if (conversation.takes("openCredits") && !conversation.takes("send")) {
        Column(Modifier.navigationBarsPadding().padding(16.dp).fillMaxWidth()) {
            Button(onClick = { scope.launch { Oscuru.act("openCredits") } }, modifier = Modifier.fillMaxWidth()) {
                Text(if (conversation.state.optBoolean("verified")) "Buy credits to start" else "Sign in with Google to start")
            }
        }
        return
    }
    Column(Modifier.navigationBarsPadding().imePadding()) {
        val prompts = if (conversation.state.isNull("prompts")) emptyList() else conversation.state.optJSONArray("prompts").strings()
        if (prompts.isNotEmpty() && !working) {
            LazyRow(contentPadding = PaddingValues(horizontal = 12.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                items(prompts) { prompt -> SuggestionChip(onClick = { text = prompt }, label = { Text(prompt) }) }
            }
        }
        Row(Modifier.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
            OutlinedTextField(
                value = text,
                onValueChange = { text = it },
                placeholder = { Text("Describe the edit") },
                modifier = Modifier.weight(1f),
                shape = RoundedCornerShape(24.dp),
                maxLines = 4,
            )
            Spacer(Modifier.size(8.dp))
            if (working && conversation.takes("stop")) {
                IconButton(onClick = { scope.launch { Oscuru.act("stop") } }) { Icon(Icons.Filled.Stop, contentDescription = "Stop") }
            } else {
                IconButton(
                    enabled = text.isNotBlank(),
                    onClick = {
                        val words = text
                        text = ""
                        scope.launch {
                            Oscuru.act("type", JSONObject().put("text", words))
                            Oscuru.act("send")
                        }
                    },
                ) { Icon(Icons.AutoMirrored.Filled.Send, contentDescription = "Send") }
            }
        }
    }
}

// MARK: Over the conversation: the assistant's consent and credits

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun Overlays(tree: Screen, conversation: Screen) {
    val scope = rememberCoroutineScope()
    when (conversation.state.optString("overlay")) {
        "consent" -> AlertDialog(
            onDismissRequest = { scope.launch { Oscuru.act("notNow") } },
            title = { Text("The assistant needs to see your photo") },
            text = {
                Text(
                    "Each time you ask the assistant something, Oscuru sends your words, previews of the photo, its settings and " +
                        "its capture details, and any pictures you give it for a style, to an AI model made by OpenAI, through " +
                        "Oscuru's server. Nothing is sent until you allow it.",
                )
            },
            confirmButton = { TextButton(onClick = { scope.launch { Oscuru.act("allow") } }) { Text("Allow") } },
            dismissButton = { TextButton(onClick = { scope.launch { Oscuru.act("notNow") } }) { Text("Not now") } },
        )
        "credits" -> tree.find("credits")?.let { Credits(it) }
    }
}

/** Credits: the balance, signing in with Google, and the packs on Google Play. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun Credits(credits: Screen) {
    val scope = rememberCoroutineScope()
    val state = credits.state
    val verified = state.optBoolean("verified")
    val packs = state.optJSONArray("packs").strings()
    LaunchedEffect(packs) { Host.loadPrices(packs) }
    ModalBottomSheet(onDismissRequest = { scope.launch { Oscuru.act("done") } }) {
        Column(Modifier.padding(horizontal = 24.dp).padding(bottom = 32.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text("Credits", style = MaterialTheme.typography.headlineSmall)
            if (verified) {
                val balance = if (state.isNull("balance")) null else state.optDouble("balance")
                Text(
                    when {
                        balance == null -> "Balance: …"
                        balance > 0 && balance < 0.01 -> "Balance: less than 1 credit"
                        else -> "Balance: ${kotlin.math.floor(balance * 100).toInt()} credits"
                    },
                    style = MaterialTheme.typography.titleMedium,
                )
                packs.forEach { pack ->
                    val count = pack.substringAfterLast(".")
                    ListItem(
                        headlineContent = { Text("$count credits") },
                        trailingContent = {
                            FilledTonalButton(
                                enabled = credits.takes("buy") && !state.optBoolean("busy"),
                                onClick = { scope.launch { Oscuru.act("buy", JSONObject().put("pack", pack)) } },
                            ) {
                                if (state.optString("buying") == pack) CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                                else Text(Host.prices[pack] ?: "Buy")
                            }
                        },
                    )
                }
                if (state.optBoolean("waitingForApproval")) {
                    Text("Your purchase is waiting to be paid. Its credits arrive once it is.", style = MaterialTheme.typography.bodyMedium)
                }
            } else {
                Text(
                    "Sign in with your Google account to get your credits. They stay with your Google account on every Android phone.",
                    style = MaterialTheme.typography.bodyMedium,
                )
                Button(
                    enabled = credits.takes("verify"),
                    onClick = { scope.launch { Oscuru.act("verify") } },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    if (state.optBoolean("verifying")) CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                    else Text("Sign in with Google")
                }
            }
            Text(
                "Credits pay for the assistant. They belong to your Google account and never expire.",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
    if (!state.isNull("problem") && state.optString("problem").isNotEmpty()) {
        AlertDialog(
            onDismissRequest = { scope.launch { Oscuru.act("dismissProblem") } },
            confirmButton = { TextButton(onClick = { scope.launch { Oscuru.act("dismissProblem") } }) { Text("OK") } },
            title = { Text("Credits") },
            text = { Text(state.optString("problem")) },
        )
    }
}

// MARK: The platform's screens

/** A picker the application asked for: Android's own document picker, its files copied for Swift to read. */
@Composable
private fun PlatformRequest(request: Screen) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val kind = request.state.optString("kind")
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        scope.launch {
            if (uris.isEmpty()) {
                Oscuru.act("cancel")
            } else {
                val paths = withContext(Dispatchers.IO) { uris.map { copyPicked(context, it).path } }
                Oscuru.act("pick", JSONObject().put("paths", JSONArray(paths)))
            }
        }
    }
    val sheet = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        scope.launch { Oscuru.act("done") }
    }
    LaunchedEffect(request.state.toString()) {
        when (kind) {
            "photos", "photoFiles" -> picker.launch(arrayOf("image/*", "application/octet-stream"))
            "share" -> sheet.launch(shareIntent(context, request.state.optJSONArray("paths").strings().map(::File)))
            else -> Oscuru.act(if (request.takes("cancel")) "cancel" else "done")
        }
    }
}

/** Android's share sheet for the files the application made. */
private fun shareIntent(context: Context, files: List<File>): Intent {
    val uris = ArrayList(files.map { FileProvider.getUriForFile(context, "${context.packageName}.files", it) })
    val send = if (uris.size == 1) {
        Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_STREAM, uris[0])
    } else {
        Intent(Intent.ACTION_SEND_MULTIPLE).putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
    }
    send.type = files.firstOrNull()?.let { Oscuru.mimeType(it) } ?: "image/jpeg"
    send.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    return Intent.createChooser(send, null)
}

private fun copyPicked(context: Context, uri: Uri): File {
    val name = context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
        if (it.moveToFirst()) it.getString(0) else null
    } ?: "photo.dng"
    val folder = File(context.cacheDir, "picked/${System.nanoTime()}").apply { mkdirs() }
    val file = File(folder, name)
    context.contentResolver.openInputStream(uri)!!.use { input -> file.outputStream().use { input.copyTo(it) } }
    return file
}
