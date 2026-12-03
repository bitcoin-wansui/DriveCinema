package app.drivecinema.ui

import android.content.Intent
import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material.icons.filled.LibraryAdd
import androidx.compose.material.icons.filled.Movie
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Subtitles
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.drivecinema.BuildInfo
import app.drivecinema.library.LibraryData
import app.drivecinema.library.LibraryEntry
import app.drivecinema.player.PlayerActivity
import app.drivecinema.tmdb.TmdbClient
import coil3.compose.AsyncImage
import java.text.DateFormat
import java.util.Date

@Composable
fun DriveCinemaRoot(vm: AppViewModel, onConnect: () -> Unit) {
    val account by vm.account.collectAsStateWithLifecycle()
    Surface(Modifier.fillMaxSize(), color = CinemaColors.canvas) {
        if (account == null) ConnectScreen(vm, onConnect) else MainScreen(vm)
    }
    vm.message?.let { text ->
        AlertDialog(onDismissRequest = { vm.message = null }, confirmButton = { TextButton({ vm.message = null }) { Text("知道了") } },
            title = { Text("DriveCinema") }, text = { Text(text) })
    }
}

@Composable
private fun rememberLocalVideoPicker(): () -> Unit {
    val context = LocalContext.current
    val launcher = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        if (uri != null) context.startActivity(PlayerActivity.local(context, uri))
    }
    return { launcher.launch(arrayOf("video/*")) }
}

@Composable
private fun ConnectScreen(vm: AppViewModel, onConnect: () -> Unit) {
    val pickLocal = rememberLocalVideoPicker()
    Column(
        Modifier.fillMaxSize().background(CinemaColors.canvas).padding(32.dp),
        verticalArrangement = Arrangement.Center, horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text("DriveCinema", style = MaterialTheme.typography.displaySmall, fontWeight = FontWeight.Bold)
        Spacer(Modifier.height(12.dp))
        Text("你的 Google Drive，自己的影视库。", color = CinemaColors.muted)
        Spacer(Modifier.height(40.dp))
        Button(onConnect, enabled = !vm.connecting, modifier = Modifier.fillMaxWidth().height(52.dp)) {
            if (vm.connecting) CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp, color = Color.White)
            else Text("连接 Google Drive")
        }
        Spacer(Modifier.height(12.dp))
        OutlinedButton(pickLocal, modifier = Modifier.fillMaxWidth().height(52.dp)) { Text("播放本地视频") }
        Spacer(Modifier.height(28.dp))
        Text(
            "DriveCinema 直接用你的授权读取 Drive 里的视频，不经过任何中转服务器。浏览和播放只需要读取权限。" +
                "Google 提示「尚未验证此应用」时，点「高级」后继续。",
            color = CinemaColors.muted, style = MaterialTheme.typography.bodySmall, textAlign = TextAlign.Center,
        )
    }
}

@Composable
private fun MainScreen(vm: AppViewModel) {
    val data by vm.library.collectAsStateWithLifecycle()
    val entries = remember(data) { LibraryEntry.group(data) }
    val detail = vm.detailKey?.let { key -> entries.firstOrNull { it.key == key } }
    if (detail != null) {
        BackHandler { vm.detailKey = null }
        DetailScreen(vm, detail, data)
        return
    }
    BackHandler(enabled = vm.tab == 1 && vm.folders.size > 1) { vm.folderBack() }
    Scaffold(
        containerColor = CinemaColors.canvas,
        bottomBar = {
            NavigationBar(containerColor = CinemaColors.surface) {
                listOf(Icons.Filled.Movie to "影视库", Icons.Filled.Folder to "文件", Icons.Filled.Settings to "设置").forEachIndexed { index, (icon, label) ->
                    NavigationBarItem(selected = vm.tab == index, onClick = { vm.tab = index }, icon = { Icon(icon, null) }, label = { Text(label) })
                }
            }
        },
    ) { padding ->
        Box(Modifier.padding(padding)) {
            when (vm.tab) {
                0 -> LibraryScreen(vm, data, entries)
                1 -> FilesScreen(vm)
                else -> SettingsScreen(vm, data)
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun LibraryScreen(vm: AppViewModel, data: LibraryData, entries: List<LibraryEntry>) {
    val scanning by vm.scanning.collectAsStateWithLifecycle()
    val error by vm.libraryError.collectAsStateWithLifecycle()
    var searching by rememberSaveable { mutableStateOf(false) }
    var query by rememberSaveable { mutableStateOf("") }
    val shown = if (query.isBlank()) entries else entries.filter { it.title.contains(query.trim(), ignoreCase = true) || it.parsedTitle.contains(query.trim(), ignoreCase = true) }
    val continuing = remember(data, entries) {
        entries.mapNotNull { entry -> entry.episodes.mapNotNull { data.watch[it.file.id] }.filter { !it.watched && it.fraction in 0.02f..0.95f }.maxOfOrNull { it.updatedAt }?.let { entry to it } }
            .sortedByDescending { it.second }.map { it.first }.take(12)
    }
    Column(Modifier.fillMaxSize()) {
        TopAppBar(
            title = {
                if (searching) OutlinedTextField(query, { query = it }, placeholder = { Text("搜索片库") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                else Text("影视库")
            },
            actions = {
                IconButton({ searching = !searching; if (!searching) query = "" }) { Icon(Icons.Filled.Search, "搜索") }
                IconButton(vm::scanAll, enabled = scanning.isEmpty()) { Icon(Icons.Filled.Refresh, "刷新影视库") }
            },
            colors = TopAppBarDefaults.topAppBarColors(containerColor = CinemaColors.canvas),
        )
        if (scanning.isNotEmpty()) LinearProgressIndicator(Modifier.fillMaxWidth())
        error?.let { ErrorBanner(it, vm::clearLibraryError) }
        if (entries.isEmpty()) {
            EmptyState(
                if (scanning.isNotEmpty()) "正在扫描 Drive…" else "这里还没有影片",
                "在「文件」里把影视文件夹加入影视库，或扫描整个云端硬盘。",
                if (scanning.isEmpty()) "扫描整个云端硬盘" else null,
            ) { vm.addRoot("root", AppViewModel.ROOT_NAME) }
            return
        }
        LazyVerticalGrid(GridCells.Adaptive(112.dp), contentPadding = androidx.compose.foundation.layout.PaddingValues(16.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
            if (continuing.isNotEmpty() && query.isBlank()) {
                item(span = { GridItemSpan(maxLineSpan) }) {
                    Column {
                        SectionTitle("继续观看")
                        LazyRow(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            items(continuing, key = { it.key }) { entry -> Box(Modifier.width(112.dp)) { PosterCard(entry, data) { vm.detailKey = entry.key } } }
                        }
                    }
                }
                item(span = { GridItemSpan(maxLineSpan) }) { SectionTitle("最近添加") }
            }
            items(shown, key = { it.key }) { entry -> PosterCard(entry, data) { vm.detailKey = entry.key } }
        }
    }
}

@Composable
private fun SectionTitle(text: String) = Text(text, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(bottom = 8.dp))

@Composable
private fun PosterCard(entry: LibraryEntry, data: LibraryData, onClick: () -> Unit) {
    val progress = entry.episodes.mapNotNull { data.watch[it.file.id] }.filter { !it.watched }.maxByOrNull { it.updatedAt }?.fraction ?: 0f
    Column(Modifier.clickable(onClick = onClick)) {
        Box(Modifier.fillMaxWidth().aspectRatio(2f / 3f).clip(RoundedCornerShape(8.dp))
            .background(Brush.linearGradient(listOf(CinemaColors.raised, CinemaColors.surface)))) {
            val poster = TmdbClient.image(entry.metadata?.posterPath)
            if (poster != null) AsyncImage(poster, entry.title, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
            else Text(entry.title, Modifier.align(Alignment.Center).padding(10.dp), textAlign = TextAlign.Center, fontWeight = FontWeight.Bold, maxLines = 4)
            if (progress > 0f) LinearProgressIndicator({ progress }, Modifier.align(Alignment.BottomCenter).fillMaxWidth().padding(6.dp))
        }
        Spacer(Modifier.height(6.dp))
        Text(entry.title, style = MaterialTheme.typography.bodySmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
        if (entry.isSeries) Text("${entry.episodes.size} 集", style = MaterialTheme.typography.labelSmall, color = CinemaColors.muted)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun DetailScreen(vm: AppViewModel, entry: LibraryEntry, data: LibraryData) {
    val context = LocalContext.current
    val seasons = entry.seasons
    var season by rememberSaveable(entry.key) { mutableStateOf(entry.next(data.watch).season ?: seasons.firstOrNull() ?: 1) }
    val episodes = if (seasons.size > 1) entry.episodes.filter { (it.season ?: 1) == season } else entry.episodes
    fun play(fileId: String) {
        val items = vm.playback(entry, data)
        context.startActivity(PlayerActivity.drive(context, items, items.indexOfFirst { it.id == fileId }.coerceAtLeast(0)))
    }
    LazyColumn(Modifier.fillMaxSize().background(CinemaColors.canvas)) {
        item {
            Box(Modifier.fillMaxWidth().height(260.dp)) {
                val backdrop = TmdbClient.image(entry.metadata?.backdropPath, "w780") ?: TmdbClient.image(entry.metadata?.posterPath, "w780")
                if (backdrop != null) AsyncImage(backdrop, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
                Box(Modifier.fillMaxSize().background(Brush.verticalGradient(listOf(Color.Black.copy(alpha = 0.3f), CinemaColors.canvas))))
                IconButton({ vm.detailKey = null }, Modifier.padding(top = 32.dp, start = 8.dp)) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "返回", tint = Color.White) }
                Column(Modifier.align(Alignment.BottomStart).padding(20.dp)) {
                    Text(entry.title, style = MaterialTheme.typography.headlineMedium, fontWeight = FontWeight.Bold)
                    val subtitle = listOfNotNull(entry.metadata?.year ?: entry.year?.toString(), if (entry.isSeries) "${entry.episodes.size} 集" else null).joinToString(" · ")
                    if (subtitle.isNotEmpty()) Text(subtitle, color = CinemaColors.muted)
                }
            }
        }
        item {
            Column(Modifier.padding(horizontal = 20.dp)) {
                val next = entry.next(data.watch)
                val resumed = data.watch[next.file.id]?.let { !it.watched && it.positionMs > 5_000 } == true
                Button({ play(next.file.id) }, Modifier.fillMaxWidth().height(50.dp)) {
                    Icon(Icons.Filled.PlayArrow, null)
                    Spacer(Modifier.width(6.dp))
                    Text((if (resumed) "继续播放" else "播放") + if (entry.isSeries) " · ${next.label}" else "")
                }
                Spacer(Modifier.height(8.dp))
                val allWatched = entry.episodes.all { data.watch[it.file.id]?.watched == true }
                OutlinedButton({ vm.setWatched(entry.episodes.map { it.file.id }, !allWatched) }, Modifier.fillMaxWidth()) {
                    Text(if (allWatched) "标记为未看" else "全部标记为已看")
                }
                entry.metadata?.overview?.let { Text(it, Modifier.padding(top = 16.dp), color = Color(0xFFD8D6DA), style = MaterialTheme.typography.bodyMedium) }
                if (entry.metadata == null) Text("在「设置 → TMDB」填写 Token 后会自动补全海报和简介。", Modifier.padding(top = 16.dp), color = CinemaColors.muted,
                    style = MaterialTheme.typography.bodySmall)
                if (seasons.size > 1) Row(Modifier.padding(top = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    seasons.forEach { s -> FilterChip(season == s, { season = s }, { Text("第 $s 季") }) }
                }
                Spacer(Modifier.height(8.dp))
            }
        }
        items(episodes, key = { it.file.id }) { episode ->
            val state = data.watch[episode.file.id]
            ListItem(
                headlineContent = { Text(if (entry.isSeries) episode.label else "播放此版本") },
                supportingContent = { Text(episode.file.name, maxLines = 1, overflow = TextOverflow.Ellipsis, color = CinemaColors.muted) },
                trailingContent = {
                    IconButton({ vm.setWatched(listOf(episode.file.id), state?.watched != true) }) {
                        if (state?.watched == true) Icon(Icons.Filled.CheckCircle, "已看", tint = CinemaColors.orange)
                        else Icon(Icons.Outlined.CheckCircle, "标记已看", tint = CinemaColors.muted)
                    }
                },
                colors = ListItemDefaults.colors(containerColor = CinemaColors.canvas),
                modifier = Modifier.clickable { play(episode.file.id) },
            )
            if (state != null && !state.watched && state.fraction > 0f) LinearProgressIndicator({ state.fraction }, Modifier.fillMaxWidth().padding(horizontal = 16.dp))
        }
        item { Spacer(Modifier.height(32.dp)) }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun FilesScreen(vm: AppViewModel) {
    val context = LocalContext.current
    val videoOnly by vm.videoOnly.collectAsStateWithLifecycle()
    val data by vm.library.collectAsStateWithLifecycle()
    val folder = vm.folders.last()
    val inLibrary = data.roots.any { it.folderId == folder.id }
    val items = vm.folderItems.filter { !videoOnly || it.isFolder || it.isVideo }
    Column(Modifier.fillMaxSize()) {
        TopAppBar(
            title = { Text(folder.name, maxLines = 1, overflow = TextOverflow.Ellipsis) },
            navigationIcon = { if (vm.folders.size > 1) IconButton({ vm.folderBack() }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "上一级") } },
            actions = {
                IconButton({ vm.addRoot(folder.id, folder.name); vm.message = "已把「${folder.name}」加入影视库，正在扫描。" }, enabled = !inLibrary) {
                    Icon(Icons.Filled.LibraryAdd, "添加到影视库")
                }
                IconButton(vm::loadFolder) { Icon(Icons.Filled.Refresh, "刷新") }
            },
            colors = TopAppBarDefaults.topAppBarColors(containerColor = CinemaColors.canvas),
        )
        if (vm.folderLoading) LinearProgressIndicator(Modifier.fillMaxWidth())
        vm.folderError?.let { ErrorBanner(it) { vm.loadFolder() } }
        if (!vm.folderLoading && items.isEmpty() && vm.folderError == null) EmptyState("这个文件夹是空的", null, null) {}
        LazyColumn {
            items(items, key = { it.id }) { file ->
                ListItem(
                    leadingContent = {
                        Icon(when { file.isFolder -> Icons.Filled.Folder; file.isSubtitle -> Icons.Filled.Subtitles; else -> Icons.Filled.Movie }, null,
                            tint = if (file.isFolder) CinemaColors.orange else CinemaColors.muted)
                    },
                    headlineContent = { Text(file.name, maxLines = 2, overflow = TextOverflow.Ellipsis) },
                    supportingContent = if (file.isFolder) null else ({ Text(formatSize(file.byteCount), color = CinemaColors.muted) }),
                    colors = ListItemDefaults.colors(containerColor = CinemaColors.canvas),
                    modifier = Modifier.clickable(enabled = file.isFolder || file.isVideo) {
                        if (file.isFolder) vm.openFolder(file)
                        else context.startActivity(PlayerActivity.drive(context, vm.playback(file), 0))
                    },
                )
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun SettingsScreen(vm: AppViewModel, data: LibraryData) {
    val context = LocalContext.current
    val account by vm.account.collectAsStateWithLifecycle()
    val savedToken by vm.tmdbToken.collectAsStateWithLifecycle()
    val videoOnly by vm.videoOnly.collectAsStateWithLifecycle()
    val scanning by vm.scanning.collectAsStateWithLifecycle()
    var token by rememberSaveable(savedToken) { mutableStateOf(savedToken) }
    var confirmSignOut by remember { mutableStateOf(false) }
    val pickLocal = rememberLocalVideoPicker()
    Column(Modifier.fillMaxSize()) {
        TopAppBar(title = { Text("设置") }, colors = TopAppBarDefaults.topAppBarColors(containerColor = CinemaColors.canvas))
        LazyColumn(contentPadding = androidx.compose.foundation.layout.PaddingValues(bottom = 32.dp)) {
            item { SettingsHeader("Google Drive") }
            item {
                ListItem(headlineContent = { Text(account?.name ?: "") }, supportingContent = { Text(account?.email ?: "", color = CinemaColors.muted) },
                    trailingContent = { TextButton({ confirmSignOut = true }) { Text("断开") } }, colors = ListItemDefaults.colors(containerColor = CinemaColors.canvas))
            }
            item { SettingsHeader("影视目录") }
            items(data.roots, key = { it.folderId }) { root ->
                ListItem(
                    headlineContent = { Text(root.name) },
                    supportingContent = {
                        Text(if (root.folderId in scanning) "正在扫描…" else if (root.lastScannedAt > 0) "上次扫描 " + DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT).format(Date(root.lastScannedAt)) else "尚未扫描",
                            color = CinemaColors.muted)
                    },
                    trailingContent = { IconButton({ vm.removeRoot(root.folderId) }) { Icon(Icons.Filled.Delete, "从影视库移除") } },
                    colors = ListItemDefaults.colors(containerColor = CinemaColors.canvas),
                )
            }
            item {
                Row(Modifier.padding(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(vm::scanAll, enabled = scanning.isEmpty()) { Text("刷新全部") }
                    OutlinedButton({ vm.tab = 1 }) { Text("添加文件夹") }
                }
            }
            item { SettingsHeader("TMDB") }
            item {
                Column(Modifier.padding(horizontal = 16.dp)) {
                    OutlinedTextField(token, { token = it }, label = { Text("Read Access Token") }, singleLine = true, modifier = Modifier.fillMaxWidth(),
                        visualTransformation = PasswordVisualTransformation(), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password))
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.padding(top = 8.dp)) {
                        Button({ vm.saveTmdbToken(token); vm.message = "TMDB Token 已保存，正在补全海报资料。" }) { Text("保存") }
                        TextButton({ context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://www.themoviedb.org/settings/api"))) }) { Text("获取 Token") }
                    }
                    Text("海报、简介来自 TMDB，需要你自己的 Token。", style = MaterialTheme.typography.bodySmall, color = CinemaColors.muted)
                }
            }
            item { SettingsHeader("文件浏览") }
            item {
                ListItem(headlineContent = { Text("只看视频") }, trailingContent = { Switch(videoOnly, vm::setVideoOnly) },
                    colors = ListItemDefaults.colors(containerColor = CinemaColors.canvas))
            }
            item { HorizontalDivider(Modifier.padding(vertical = 8.dp)) }
            item {
                ListItem(headlineContent = { Text("播放本地视频") }, leadingContent = { Icon(Icons.Filled.PlayArrow, null) },
                    modifier = Modifier.clickable(onClick = pickLocal), colors = ListItemDefaults.colors(containerColor = CinemaColors.canvas))
            }
            item { SettingsHeader("关于") }
            item {
                Column(Modifier.padding(horizontal = 16.dp)) {
                    Text("DriveCinema ${BuildInfo.versionName(context)} · 开源项目（MIT）", style = MaterialTheme.typography.bodyMedium)
                    TextButton({ context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://github.com/bitcoin-wansui/DriveCinema"))) }) { Text("GitHub · bitcoin-wansui/DriveCinema") }
                    Text("使用 AndroidX Media3、OkHttp、Coil、Google Play 服务（均为 Apache 2.0）。This product uses the TMDB API but is not endorsed or certified by TMDB.",
                        style = MaterialTheme.typography.bodySmall, color = CinemaColors.muted)
                }
            }
        }
    }
    if (confirmSignOut) AlertDialog(
        onDismissRequest = { confirmSignOut = false },
        title = { Text("断开 Google Drive？") },
        text = { Text("本机的片库和观看记录保留，重新连接同一个账号后恢复。要撤销 Google 授权，请到 Google 账号的「第三方连接」里移除 DriveCinema。") },
        confirmButton = { TextButton({ confirmSignOut = false; vm.signOut() }) { Text("断开") } },
        dismissButton = { TextButton({ confirmSignOut = false }) { Text("取消") } },
    )
}

@Composable
private fun SettingsHeader(text: String) =
    Text(text, Modifier.padding(start = 16.dp, top = 20.dp, bottom = 4.dp), color = CinemaColors.orange, style = MaterialTheme.typography.labelLarge)

@Composable
private fun ErrorBanner(text: String, onDismiss: () -> Unit) {
    Row(Modifier.fillMaxWidth().padding(16.dp).clip(RoundedCornerShape(10.dp)).background(CinemaColors.surface).padding(12.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Text(text, Modifier.weight(1f), style = MaterialTheme.typography.bodySmall)
        TextButton(onDismiss) { Text("好") }
    }
}

@Composable
private fun EmptyState(title: String, detail: String?, action: String?, onAction: () -> Unit) {
    Column(Modifier.fillMaxWidth().padding(40.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Icon(Icons.Filled.Movie, null, Modifier.size(48.dp), tint = CinemaColors.muted)
        Spacer(Modifier.height(12.dp))
        Text(title, style = MaterialTheme.typography.titleMedium)
        if (detail != null) Text(detail, Modifier.padding(top = 6.dp), color = CinemaColors.muted, textAlign = TextAlign.Center, style = MaterialTheme.typography.bodySmall)
        if (action != null) Button(onAction, Modifier.padding(top = 16.dp)) { Text(action) }
    }
}

private fun formatSize(bytes: Long): String = when {
    bytes <= 0 -> ""
    bytes >= 1L shl 30 -> "%.1f GB".format(bytes / (1L shl 30).toDouble())
    bytes >= 1L shl 20 -> "%.0f MB".format(bytes / (1L shl 20).toDouble())
    else -> "%.0f KB".format(bytes / 1024.0)
}
