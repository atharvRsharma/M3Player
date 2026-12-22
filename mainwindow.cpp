#include "mainwindow.h"
#include "ui_mainwindow.h"
#include "mediatypes.h"

#include <QFileDialog>
#include <QDragEnterEvent>
#include <QGridLayout>
#include <QSlider>
#include <QDropEvent>
#include <QMimeData>
#include <QKeyEvent>
#include <QDir>
#include <QMenu>
#include <QGraphicsWidget>
#include <QLabel>
#include <QAction>
#include <QScrollArea>
#include <QStyle>
#include <QLineEdit>
#include <QComboBox>
#include <QTreeView>
#include <QPdfPageNavigator>
#include <QScrollBar>
#include <QGraphicsView>
#include <QPdfView>
#include <QInputDialog>
#include <QProcess>
#include <QVideoWidget>
#include <QVideoSink>
#include <QVideoFrame>
#include <QTimer>
#include <QPushButton>
#include <QApplication>

#include <cmath>
#include <algorithm>

class GroupTile : public QPushButton {
public:
    using QPushButton::QPushButton;
};


MainWindow::MainWindow(QWidget *parent)
    : QMainWindow(parent),
    ui(new Ui::MainWindow)
{
    ui->setupUi(this);
    baseTitle = windowTitle();
    actionBack = ui->toolBar->addAction("Back", this, &MainWindow::leaveGroup);
    actionBack->setVisible(false);
    actionGroup = ui->toolBar->addAction("Group selected", this, &MainWindow::createGroup);
    actionGroup->setToolTip("Ctrl-click slots in the grid, then group them");
    actionGroup->setEnabled(false);
    holdTimer = new QTimer(this);
    holdTimer->setSingleShot(true);
    connect(holdTimer, &QTimer::timeout, this, [this] {
        if (armed && !dragActive && (QApplication::mouseButtons() & Qt::LeftButton)) {
            startDrag(armedTile);
            dragOver(container->mapFromGlobal(QCursor::pos()));
        }
    });
    hoverTimer = new QTimer(this);
    hoverTimer->setSingleShot(true);
    hoverTimer->setInterval(450);
    connect(hoverTimer, &QTimer::timeout, this, [this] {
        groupTargetValid = dragActive && hoverIntent;
        if (groupTargetValid) {
            groupTarget = hoverTile;
            dragOver(container->mapFromGlobal(QCursor::pos()));
        }
    });

    volSlider = new QSlider(Qt::Horizontal, this);
    volSlider->setRange(0, 100);
    volSlider->setValue(100);
    volSlider->setFixedWidth(180);

    QWidget *spacer = new QWidget();
    spacer->setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Preferred);
    ui->toolBar_2->addWidget(spacer);

    QWidget *spacer1 = new QWidget();
    spacer1->setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Preferred);
    ui->toolBar->addWidget(spacer1);

    action = ui->toolBar_2->addWidget(volSlider);
    action->setVisible(false);

    actionSettings = new QAction(QIcon(":/images/icons/menu.png"), "", this);
    ui->toolBar->addAction(actionSettings);
    // ui->toolBar_2->hide();

    connect(ui->actionPlay,     &QAction::triggered, this, &MainWindow::play);
    connect(ui->actionPause,    &QAction::triggered, this, &MainWindow::pause);
    updatePlaybackButton();
    connect(ui->actionOpen, &QAction::triggered, this, [this]() {
        qDebug() << "actionOpen triggered";
        openFiles();
    });
    connect(ui->actionLink,     &QAction::triggered, this, &MainWindow::openLinks);
    connect(actionSettings,     &QAction::triggered, this, &MainWindow::toggleSettings);
    connect(volSlider,          &QSlider::valueChanged, this, &MainWindow::changeVolume);

    installEventFilter(this);

    container = new QWidget(this);
    grid = new QGridLayout(container);
    grid->setSpacing(4);
    grid->setContentsMargins(0, 0, 0, 0);
    container->setAcceptDrops(true);
    container->installEventFilter(this);
    container->setAttribute(Qt::WA_AcceptTouchEvents);
    setCentralWidget(container);
    auto overlayFlags = Qt::ToolTip | Qt::FramelessWindowHint | Qt::WindowTransparentForInput | Qt::WindowDoesNotAcceptFocus;
    dropMarker = new QLabel(container, overlayFlags);
    dragPreview = new QLabel(container, overlayFlags);
    for (auto *overlay : {dropMarker, dragPreview}) {
        overlay->setAttribute(Qt::WA_ShowWithoutActivating);
        overlay->setAttribute(Qt::WA_TransparentForMouseEvents);
        overlay->setAttribute(Qt::WA_TranslucentBackground);
        overlay->setAlignment(Qt::AlignCenter);
    }
    dragPreview->setStyleSheet("background: #202020; border: 2px solid #00aaff; padding: 2px;");
    dragPreview->setWindowOpacity(0.88);
    setFocusPolicy(Qt::StrongFocus);

    rebuildDebounce = new QTimer(this);
    rebuildDebounce->setSingleShot(true);
    rebuildDebounce->setInterval(150);

    connect(rebuildDebounce, &QTimer::timeout, this, [this]() {
        for (auto &p : pendingPaths) {
            auto slot = makeSlot(p, container, this);
            if (slot) registerSlot(std::move(slot));
        }
        pendingPaths.clear();

        if (fullscreenIndex != -1) {
            exitFullscreen();
        } else {
            rebuildGrid();
        }
    });

    settings = new QWidget(nullptr, Qt::Tool | Qt::FramelessWindowHint);
    QRect r = container->rect();
    QPoint topRightGlobal = container->mapToGlobal(QPoint(r.width(), 0));
    int settingsWidth = r.width() / 4;
    settings->setGeometry(
        topRightGlobal.x() - settingsWidth,
        topRightGlobal.y(),
        settingsWidth,
        r.height()
        );
    settings->hide();

    for (QAction *act : ui->toolBar_2->actions()) {
        QWidget *w = ui->toolBar_2->widgetForAction(act);
        if (w) w->setFocusPolicy(Qt::NoFocus);
    }
    for (QAction *act : ui->toolBar->actions()) {
        QWidget *w = ui->toolBar->widgetForAction(act);
        if (w) w->setFocusPolicy(Qt::NoFocus);
    }
}
MainWindow::~MainWindow()
{
    delete ui;
}

// void MainWindow::openFiles() {
//     QStringList files = QFileDialog::getOpenFileNames(
//         this,
//         tr("Select Media"),
//         QDir::homePath()
//         );

//     for (const QString &f : files) addMedia(f);
// }

void MainWindow::openFiles() {
#ifdef Q_OS_ANDROID
    QList<QUrl> urls = QFileDialog::getOpenFileUrls(
        this,
        tr("Select Media"),
        QUrl()
        );
    qDebug() << "openFiles got urls:" << urls;
    for (const QUrl &u : urls) addMedia(u.toString());
#else
    QStringList files = QFileDialog::getOpenFileNames(
        this,
        tr("Select Media"),
        QDir::homePath()
        );
    for (const QString &f : files) addMedia(f);
#endif
}

void MainWindow::openCommandLineArgs(const QString &path) {
    pendingPaths.append(path);
    rebuildDebounce->start();
}

void MainWindow::openLinks() {
    QString url = QInputDialog::getText(this, "enter url", "url: ");
    if (url.isEmpty()) return;

    QProcess *proc = new QProcess();
    proc->start("yt-dlp.exe", {"--remote-components", "ejs:github",
                               "--js-runtimes", "node",
                               "--cookies-from-browser", "firefox",
                               "-f", "b",
                               "-g", url});

    connect(proc, &QProcess::finished, this, [=]() {
        QString out = proc->readAllStandardOutput().trimmed();
        QString err = proc->readAllStandardError().trimmed();
        qDebug() << "raw out:" << out;
        qDebug() << "err:" << err;
        QStringList urls = out.split('\n', Qt::SkipEmptyParts);
        qDebug() << "url count:" << urls.size();
        for (const QString &streamUrl : urls) {
            QString u = streamUrl.trimmed();
            qDebug() << "adding:" << u;
            if (!u.isEmpty())
                addMedia(u);
        }
        proc->deleteLater();
    });
}

void MainWindow::pause()
{
    if (fullscreenIndex != -1) mediaSlots[fullscreenIndex]->pause();
    else for (int i : selectedIndices) mediaSlots[i]->pause();
}

void MainWindow::play()
{
    if (fullscreenIndex != -1) mediaSlots[fullscreenIndex]->play();
    else for (int i : selectedIndices) mediaSlots[i]->play();
}

void MainWindow::updatePlaybackButton() {
    bool playable = false;
    bool allPlaying = true;
    auto check = [&](int index) {
        const auto &slot = mediaSlots[index];
        if (slot->type() != MediaType::Audio && slot->type() != MediaType::Video) return;
        playable = true;
        if (slot->getPlayerState() != QMediaPlayer::PlayingState) allPlaying = false;
    };
    if (fullscreenIndex != -1) check(fullscreenIndex);
    else for (int i : selectedIndices) check(i);

    bool showPause = playable && allPlaying;
    ui->actionPlay->setEnabled(playable);
    ui->actionPlay->setVisible(!showPause);
    ui->actionPause->setVisible(showPause);
}

void MainWindow::replay()
{
    if(!selectedIndices.empty()){
        for(int i = 0; i < (int)selectedIndices.size(); ++i) mediaSlots[selectedIndices[i]]->replay();
    }
}

void MainWindow::changeVolume(int value) {
    if (fullscreenIndex != -1)
        mediaSlots[fullscreenIndex]->setVolume(value / 100.0f);
}

bool MainWindow::eventFilter(QObject *obj, QEvent *event)
{
    if (armed && ((obj == this && event->type() == QEvent::WindowDeactivate) ||
        (event->type() == QEvent::KeyPress && static_cast<QKeyEvent*>(event)->key() == Qt::Key_Escape))) {
        endDrag();
        return event->type() == QEvent::KeyPress;
    }
    auto findSlotIndex = [&]() -> int {
        auto *w = qobject_cast<QWidget*>(obj);
        while (w) {
            for (int i = 0; i < (int)mediaSlots.size(); ++i )
                if (mediaSlots[i]->wrapper == w || mediaSlots[i]->border == w) return i;
            w = w->parentWidget();
        }
        return -1;
    };

    if (fullscreenIndex == -1 && (event->type() == QEvent::MouseButtonPress ||
        event->type() == QEvent::MouseButtonDblClick || event->type() == QEvent::MouseMove ||
        event->type() == QEvent::MouseButtonRelease)) {
        auto *e = static_cast<QMouseEvent*>(event);
        QPoint p = container->mapFromGlobal(e->globalPosition().toPoint());
        if (event->type() == QEvent::MouseMove && armed && (e->buttons() & Qt::LeftButton)) {
            if (!dragActive && (p - armedPos).manhattanLength() >= QApplication::startDragDistance())
                startDrag(armedTile);
            if (dragActive) { dragOver(p); return true; }
        }
        if (event->type() == QEvent::MouseButtonRelease && e->button() == Qt::LeftButton) {
            bool dragged = dragActive;
            if (dragged) finishDrop(p);
            endDrag();
            if (dragged) return true;
        }
        if (event->type() == QEvent::MouseButtonPress || event->type() == QEvent::MouseButtonDblClick) {
            endDrag();
            for (const Tile t : tiles) {
                if (!tileRect(t).contains(p)) continue;
                if (event->type() == QEvent::MouseButtonDblClick && t.isGroup && e->button() == Qt::LeftButton) {
                    openGroup(t.id);
                    return true;
                }
                if (e->button() == Qt::LeftButton && event->type() == QEvent::MouseButtonPress) {
                    armed = true;
                    armedTile = t;
                    armedPos = p;
                    holdTimer->start(QApplication::startDragTime());
                }
                if (t.isGroup && e->button() == Qt::RightButton) {
                    QMenu menu;
                    QAction *rename = menu.addAction("Rename group");
                    QAction *ungroup = menu.addAction("Ungroup");
                    QAction *chosen = menu.exec(QCursor::pos());
                    if (chosen == rename) renameGroup(t.id);
                    else if (chosen == ungroup) dissolveGroup(t.id);
                    return true;
                }
                if (t.isGroup) return true;
                break;
            }
        }
    }

    if (event->type() == QEvent::DragEnter) {
        auto *e = static_cast<QDragEnterEvent*>(event);
        e->acceptProposedAction();
        e->accept();
        return true;
    }

    if (event->type() == QEvent::DragMove) {
        auto *e = static_cast<QDragMoveEvent*>(event);
        e->acceptProposedAction();
        e->accept();
        return true;
    }

    if (event->type() == QEvent::Drop) {
        auto *e = static_cast<QDropEvent*>(event);
        for (const QUrl &url : e->mimeData()->urls()) {
            QString file = url.toLocalFile();
            if (file.endsWith(".srt", Qt::CaseInsensitive)) {
                int target = hoveredIndex != -1 ? hoveredIndex :
                                 !selectedIndices.empty() ? selectedIndices[0] : -1;
                if (target != -1 && mediaSlots[target]->type() == MediaType::Video) {
                    auto *vid = static_cast<VideoSlot*>(mediaSlots[target].get());
                    vid->loadExternalSubtitles(file);
                }
            } else {
                if (!file.isEmpty()) {
                    if (QFileInfo(file).isDir()) {
                        for (const auto &sub : QDir(file).entryInfoList(QDir::Files))
                            addMedia(sub.filePath());
                    } else {
                        addMedia(file);
                    }
                }
            }
        }
        return true;
    }

    if (event->type() == QEvent::MouseMove) {
        if (fullscreenIndex != -1 && mediaSlots[fullscreenIndex]->type() == MediaType::Pdf) {
            auto *pdf = static_cast<PdfSlot*>(mediaSlots[fullscreenIndex].get());
            if (obj == pdf->viewer->viewport()) {
                auto *e = static_cast<QMouseEvent*>(event);
                if (pdf->viewer->dragging) {
                    pdf->viewer->extendSelection(e->pos());
                    return true;
                }
                if (pdf->processLinks(e->pos(), false))
                    pdf->viewer->viewport()->setCursor(Qt::PointingHandCursor);
                else
                    pdf->viewer->viewport()->setCursor(Qt::IBeamCursor);
                return true;
            }
        }
    }

    if (event->type() == QEvent::HoverEnter) {
        int i = findSlotIndex();
        if (i != -1) {
            hoveredIndex = i;
            if (mediaSlots[hoveredIndex]->type() != MediaType::Pdf) mediaSlots[hoveredIndex]->toggleMediaControls(true);
            highlight();
            setFocus();
        }
        return true;
    }

    if (event->type() == QEvent::HoverLeave) {
        if (justClicked) { justClicked = false; return true; }
        int oldHovered = hoveredIndex;
        hoveredIndex = -1;
        bool onlyHovered = std::find(selectedIndices.begin(), selectedIndices.end(), oldHovered) == selectedIndices.end();
        if (oldHovered >= 0 && oldHovered < (int)mediaSlots.size() && onlyHovered)
            mediaSlots[oldHovered]->toggleMediaControls(false);

        highlight();
        setFocus();
        return true;
    }

    if (event->type() == QEvent::MouseButtonDblClick) {
        auto *e = static_cast<QMouseEvent*>(event);
        if (e->button() == Qt::LeftButton) {
            int i = findSlotIndex();
            if (fullscreenIndex == -1 && i != -1)
                enterFullscreen(i);
            else if (fullscreenIndex != -1)
                exitFullscreen();
            return true;
        }
    }


    if (event->type() == QEvent::MouseButtonPress) {
        auto *e = static_cast<QMouseEvent*>(event);

        if (e->button() == Qt::LeftButton) {
            int i = findSlotIndex();
            bool ctrl = e->modifiers() & Qt::ControlModifier;

            if (fullscreenIndex != -1) {
                if (mediaSlots[fullscreenIndex]->type() == MediaType::Pdf) {
                    auto *pdf = static_cast<PdfSlot*>(mediaSlots[fullscreenIndex].get());

                    if (obj == pdf->thumbnailView->viewport() && pdf->thumbnailView->isVisible()) {
                        QPointF sp = pdf->thumbnailView->mapToScene(e->pos());
                        pdf->syncPageToThumbnail(sp);
                        return true;
                    }

                    if (obj == pdf->viewer->viewport()) {
                        pdf->linkHighlight->hide();
                        pdf->viewer->beginSelection(e->pos());
                        return true;
                    }
                }
            }

            if (i != -1) {
                justClicked = true;
                if (!ctrl) {
                    for (int j : selectedIndices)
                        mediaSlots[j]->toggleMediaControls(false);
                    selectedIndices.clear();
                }
                if (std::find(selectedIndices.begin(), selectedIndices.end(), i) == selectedIndices.end())
                    selectedIndices.emplace_back(i);

                for (int j : selectedIndices)
                    mediaSlots[j]->toggleMediaControls(true);

                highlight();
                setFocus();
                if (mediaSlots[i]->type() == MediaType::Pdf || mediaSlots[i]->type() == MediaType::Image) return false;
                return true;
            }

            else {
                if (!ctrl) {
                    for (int j : selectedIndices)
                        mediaSlots[j]->toggleMediaControls(false);
                    selectedIndices.clear();
                    highlight();
                }
            }
        }

        else if (e->button() == Qt::RightButton) {
            int i = findSlotIndex();
            if (i < 0) return false;
            if (i == fullscreenIndex && mediaSlots[i]->type() == MediaType::Pdf) {
                auto *pdf = static_cast<PdfSlot*>(mediaSlots[i].get());
                if (obj == pdf->viewer->viewport() && pdf->viewer->selectionMenu(e->pos())) return true;
            }
            QMenu menu;
            QAction *closeAct = menu.addAction("Close");
            QAction *moveOut = openGroupId && fullscreenIndex == -1 ? menu.addAction("Move out of group") : nullptr;
            QAction *replayAct = nullptr;
            if (mediaSlots[i]->type() == MediaType::Audio || mediaSlots[i]->type() == MediaType::Video) replayAct = menu.addAction("Replay");
            QAction *selectedAct = menu.exec(QCursor::pos());
            if (moveOut && selectedAct == moveOut) { moveOutOfGroup(i); return true; }

            if (selectedAct == closeAct) {
                if (fullscreenIndex == -1) {
                    if (selectedIndices.size() > 1) {
                        for (int j = (int)selectedIndices.size() - 1; j >= 0; --j)
                            removeMedia(selectedIndices[j]);
                    }

                    else if (hoveredIndex != -1)
                        removeMedia(hoveredIndex);

                    else if (selectedIndices.size() == 1 && selectedIndices[0] == i) {
                        removeMedia(i);
                    }
                }
                else removeMedia(fullscreenIndex);
            }

            else if (replayAct && selectedAct == replayAct) {
                if(fullscreenIndex == -1) {
                    if (selectedIndices.size() > 1) {
                        for (int j = (int)selectedIndices.size() - 1; j >= 0; --j)
                            mediaSlots[selectedIndices[j]]->replay();
                    }

                    else if (hoveredIndex != -1)
                        mediaSlots[hoveredIndex]->replay();

                    else if (selectedIndices.size() == 1 && selectedIndices[0] == i) {
                        mediaSlots[i]->replay();
                    }
                }

                else mediaSlots[fullscreenIndex]->replay();
            }
            return true;
        }
    }

    if (event->type() == QEvent::MouseButtonRelease) {
        auto *e = static_cast<QMouseEvent*>(event);

        if (fullscreenIndex != -1) {
            if(mediaSlots[fullscreenIndex]->type() == MediaType::Pdf) {
                auto *pdf = static_cast<PdfSlot*>(mediaSlots[fullscreenIndex].get());
                if (e->button() == Qt::LeftButton && obj == pdf->viewer->viewport() && pdf->viewer->dragging) {
                    if (!pdf->viewer->finishSelection(e->pos())) pdf->processLinks(e->pos());
                    return true;
                }
            }
        }
    }

    if (event->type() == QEvent::Resize) {
        if (fullscreenIndex == -1) {
            for (int i = 0; i < (int)mediaSlots.size(); ++i) {
                if (mediaSlots[i]->wrapper == obj) {
                    mediaSlots[i]->onResize();
                    return true;
                }
            }
        } else {
            mediaSlots[fullscreenIndex]->wrapper->setGeometry(container->rect());
            mediaSlots[fullscreenIndex]->onResize();
        }
    }

    if (event->type() == QEvent::KeyPress) {
        auto *e = static_cast<QKeyEvent*>(event);

        if (e->key() == Qt::Key_Space) {
            if (!e->isAutoRepeat()) {
                updatePlaybackButton();
                if (ui->actionPause->isVisible()) pause();
                else if (ui->actionPlay->isEnabled()) play();
            }
            return true;
        }

        if (e->key() == Qt::Key_Delete) {
            if (!selectedIndices.empty()) {
                for(int j = (int)selectedIndices.size() - 1; j >= 0; --j) {
                    removeMedia(selectedIndices[j]);
                }
            }
        }

        if (e->key() == Qt::Key_M) {
            if (!selectedIndices.empty()) {
                for(int j{}; j < (int)selectedIndices.size(); ++j) {
                    mediaSlots[selectedIndices[j]]->toggleMute();
                }
            }
        }

        if (e->key() == Qt::Key_R) {
            replay();
        }

        if (e->key() == Qt::Key_F) {
            if (e->key() == Qt::Key_F && e->modifiers() & Qt::ControlModifier) {
                if (fullscreenIndex != -1 && mediaSlots[fullscreenIndex]->type() == MediaType::Pdf) {
                    auto *pdf = static_cast<PdfSlot*>(mediaSlots[fullscreenIndex].get());
                    pdf->enableSearch(true);
                }
            }
            else if(e->key() == Qt::Key_F && !e->modifiers()) {
                if (selectedIndices.empty()) return true;
                if (fullscreenIndex == -1) {
                    enterFullscreen(selectedIndices[0]);
                    // mediaSlots[fullscreenIndex]->toggleMediaControls(true);
                }
                else exitFullscreen();
            }
        }

        if(e->key() == Qt::Key_Escape) {
            if (fullscreenIndex != -1 && mediaSlots[fullscreenIndex]->type() == MediaType::Pdf) {
                auto *pdf = static_cast<PdfSlot*>(mediaSlots[fullscreenIndex].get());
                pdf->enableSearch(false);
            }
            else if (fullscreenIndex != -1) exitFullscreen();
            else if (openGroupId) leaveGroup();

        }


        if (e->key() == Qt::Key_Up || e->key() == Qt::Key_Down || e->key() == Qt::Key_Left || e->key() == Qt::Key_Right) {
            bool ctrl = e->modifiers() & Qt::ControlModifier;
            int vertValue = e->key() == Qt::Key_Up ? 1 : e->key() == Qt::Key_Down ? -1 : 0;
            int horValue  = e->key() == Qt::Key_Right ? 1 : e->key() == Qt::Key_Left ? -1 : 0;
            std::vector<int> visible;
            for (const Tile &t : tiles)
                if (!t.isGroup) visible.push_back(indexOfUid(t.id));
            if (visible.empty()) return true;
            int n = static_cast<int>(visible.size());
            int cols = static_cast<int>(std::ceil(std::sqrt(tiles.size())));
            if (selectedIndices.empty()) selectedIndices.emplace_back(visible.front());
            int oldIndex = selectedIndices[0];
            int pos = int(std::find(visible.begin(), visible.end(), oldIndex) - visible.begin());
            int row = pos / cols;
            int col = pos % cols;
            row -= vertValue;
            col += horValue;
            int newIndex = row * cols + col;

            if (fullscreenIndex != -1) {
                if (ctrl) {
                    if (newIndex >= 0 && newIndex < n) {
                        selectedIndices[0] = visible[newIndex];
                        exitFullscreen();
                        enterFullscreen(selectedIndices[0]);
                    }
                }
                else {
                    if (vertValue != 0) {
                        if (mediaSlots[fullscreenIndex]->type() == MediaType::Pdf)
                            mediaSlots[fullscreenIndex]->scroll(vertValue * -40);
                        else {
                            mediaSlots[fullscreenIndex]->adjustVolume(vertValue * 0.05f);
                            volSlider->setValue(mediaSlots[fullscreenIndex]->getVolume() * 100);
                        }
                    }
                    if (horValue != 0)
                        horValue > 0 ? mediaSlots[fullscreenIndex]->forward() : mediaSlots[fullscreenIndex]->backward();
                }
            }
            else if (fullscreenIndex == -1 && !ctrl) {
                if (newIndex >= 0 && newIndex < n) {
                    mediaSlots[oldIndex]->toggleMediaControls(false);
                    selectedIndices[0] = visible[newIndex];
                    mediaSlots[visible[newIndex]]->toggleMediaControls(true);
                }
                highlight();
            }
            return true;
        }


        if (e->key() == Qt::Key_A) {
            bool ctrl = e->modifiers() & Qt::ControlModifier;
            if (ctrl) {
                if (selectedIndices.size() == size_t(std::count_if(tiles.begin(), tiles.end(), [](Tile t) { return !t.isGroup; }))) {
                    selectedIndices.clear();
                }

                else {
                    selectedIndices.clear();
                    for (const Tile &t : tiles)
                        if (!t.isGroup) selectedIndices.emplace_back(indexOfUid(t.id));
                }
                highlight();
            }
        }

        if(e->key() == Qt::Key_C && !e->modifiers()) {
            toggleSettings();
        }

        if (e->key() == Qt::Key_Minus || e->key() == Qt::Key_Plus) {
            if (fullscreenIndex != -1) {
                qreal factor = e->key() == Qt::Key_Minus ? 0.8 :  e->key() == Qt::Key_Plus ? 1.2 : 1;
                mediaSlots[fullscreenIndex]->zoom(factor);
            }
        }
    }

    return QMainWindow::eventFilter(obj, event);
}

void MainWindow::toggleSettings() {
    if (fullscreenIndex != -1) {

        if(!settings->isVisible()) {
            QRect r = container->rect();

            QPoint topRightGlobal =
                container->mapToGlobal(QPoint(r.width(), 0));

            int settingsWidth = r.width() / 4;

            settings->setGeometry(
                topRightGlobal.x() - settingsWidth,
                topRightGlobal.y(),
                settingsWidth,
                r.height()
                );
            settings->setVisible(true);
            mediaSlots[fullscreenIndex]->showSettings(settings);
        }
        else settings->setVisible(false);
    }
}

void MainWindow::enterFullscreen(int index) {
    endDrag();
    actionGroup->setVisible(false);
    for (auto &entry : groupTiles) entry.second->hide();
    actionBack->setVisible(false);
    hoveredIndex = -1;
    mediaSlots[index]->border->setStyleSheet("border: none;");

    if (mediaSlots[index]->type() != MediaType::Pdf && mediaSlots[index]->type() != MediaType::Image) action->setVisible(true);
    else action->setVisible(false);

    ui->toolBar_2->update();
    fullscreenIndex = index;

    if (mediaSlots[index]->type() == MediaType::Pdf) {
        auto *pdf = static_cast<PdfSlot*>(mediaSlots[index].get());
        pdf->toggleMediaControls(true);
    }

    grid->removeWidget(mediaSlots[index]->wrapper);
    mediaSlots[index]->wrapper->setParent(container);
    mediaSlots[index]->wrapper->setGeometry(container->rect());
    mediaSlots[index]->wrapper->raise();
    mediaSlots[index]->wrapper->show();
    mediaSlots[index]->onResize();

    for (int i = 0; i < (int)mediaSlots.size(); ++i) {
        if (i != index) {
            mediaSlots[i]->wrapper->hide();
            if (mediaSlots[i]->type() == MediaType::Video) {
                auto *vid = static_cast<VideoSlot*>(mediaSlots[i].get());
                vid->subtitleOverlay->hide();
            }
        }
    }

    highlight();
}

void MainWindow::exitFullscreen() {
    if (fullscreenIndex != -1) {
        if (fullscreenIndex != -1 && mediaSlots[fullscreenIndex]->type() == MediaType::Pdf) {
            auto *pdf = static_cast<PdfSlot*>(mediaSlots[fullscreenIndex].get());
            pdf->navBar->hide();
            pdf->viewer->clearSelection();
            pdf->sidePanel->hide();
            pdf->findBar->hide();
        }
        settings->hide();

        action->setVisible(false);
        ui->toolBar_2->update();
        mediaSlots[fullscreenIndex]->wrapper->setParent(container);
        rebuildGrid();
        mediaSlots[fullscreenIndex]->onResize();

        if(settings->isVisible()) settings->setVisible(false);
        fullscreenIndex = -1;
        updateGroupUi();
        updatePlaybackButton();
    }
}


void MainWindow::addMedia(const QString &path) {
    auto slot = makeSlot(path, container, this);
    if (!slot) return;
    registerSlot(std::move(slot));
    //if (fullscreenIndex == -1) rebuildGrid();
    if(fullscreenIndex != -1) {
        exitFullscreen();
        return;
    }
    rebuildGrid();
}

void MainWindow::registerSlot(std::unique_ptr<MediaSlot> s) {
    QMediaPlayer *player = nullptr;
    if (s->type() == MediaType::Video) player = static_cast<VideoSlot*>(s.get())->player;
    else if (s->type() == MediaType::Audio) player = static_cast<AudioSlot*>(s.get())->player;
    if (player) connect(player, &QMediaPlayer::playbackStateChanged, this, &MainWindow::updatePlaybackButton, Qt::QueuedConnection);
    s->uid = nextUid++;
    s->group = openGroupId;
    mediaSlots.push_back(std::move(s));
}

int MainWindow::indexOfUid(int uid) const {
    for (int i = 0; i < int(mediaSlots.size()); ++i)
        if (mediaSlots[i]->uid == uid) return i;
    return -1;
}

std::vector<int> MainWindow::memberUids(int gid) const {
    std::vector<int> members;
    for (const auto &s : mediaSlots)
        if (s->group == gid) members.push_back(s->uid);
    return members;
}

std::vector<MainWindow::Tile> MainWindow::computeTopTiles() const {
    std::vector<Tile> top;
    QSet<int> seen;
    for (const auto &s : mediaSlots) {
        if (!s->group) top.push_back({false, s->uid});
        else if (!seen.contains(s->group)) {
            seen.insert(s->group);
            top.push_back({true, s->group});
        }
    }
    return top;
}

void MainWindow::applyOrder(const std::vector<Tile> &top, int overrideGid, const std::vector<int> &overrideMembers) {
    std::vector<int> order, selected;
    for (int i : selectedIndices) selected.push_back(mediaSlots[i]->uid);
    for (const Tile &t : top) {
        if (!t.isGroup) order.push_back(t.id);
        else {
            auto members = t.id == overrideGid ? overrideMembers : memberUids(t.id);
            order.insert(order.end(), members.begin(), members.end());
        }
    }
    std::map<int, int> positions;
    for (int i = 0; i < int(mediaSlots.size()); ++i) positions[mediaSlots[i]->uid] = i;
    std::vector<std::unique_ptr<MediaSlot>> sorted;
    for (int uid : order) sorted.push_back(std::move(mediaSlots[positions.at(uid)]));
    mediaSlots.swap(sorted);
    selectedIndices.clear();
    for (int uid : selected) selectedIndices.push_back(indexOfUid(uid));
    hoveredIndex = -1;
    rebuildGrid();
}

void MainWindow::reorderDragged(const Tile &dragged, int insertion) {
    auto order = tiles;
    auto from = std::find_if(order.begin(), order.end(), [&](Tile t) { return t.isGroup == dragged.isGroup && t.id == dragged.id; });
    if (from == order.end() || insertion < 0 || insertion > int(order.size())) return;
    int original = int(from - order.begin());
    if (original < insertion) --insertion;
    if (original == insertion) return;
    order.erase(from);
    order.insert(order.begin() + insertion, dragged);
    if (!openGroupId) applyOrder(order, 0, {});
    else {
        std::vector<int> members;
        for (Tile t : order) members.push_back(t.id);
        applyOrder(computeTopTiles(), openGroupId, members);
    }
}

void MainWindow::createGroup() {
    if (fullscreenIndex != -1 || openGroupId || selectedIndices.empty()) return;
    int gid = nextGroupId++;
    groupNames[gid] = QString("Group %1").arg(gid);
    for (int i : selectedIndices) mediaSlots[i]->group = gid;
    rebuildGrid();
}

void MainWindow::makeGroup(int slotUid, const Tile &target) {
    auto top = computeTopTiles();
    top.erase(std::remove_if(top.begin(), top.end(), [&](Tile t) { return !t.isGroup && t.id == slotUid; }), top.end());
    int gid = target.id;
    if (!target.isGroup) {
        gid = nextGroupId++;
        groupNames[gid] = QString("Group %1").arg(gid);
        mediaSlots[indexOfUid(target.id)]->group = gid;
        for (Tile &t : top)
            if (!t.isGroup && t.id == target.id) t = {true, gid};
    }
    auto members = memberUids(gid);
    mediaSlots[indexOfUid(slotUid)]->group = gid;
    members.push_back(slotUid);
    applyOrder(top, gid, members);
}

void MainWindow::dissolveGroup(int gid) {
    for (auto &s : mediaSlots)
        if (s->group == gid) s->group = 0;
    rebuildGrid();
}

void MainWindow::moveOutOfGroup(int index) {
    mediaSlots[index]->group = 0;
    switchSpace(openGroupId);
}

void MainWindow::renameGroup(int gid) {
    QString name = QInputDialog::getText(this, "Rename group", "Name:", QLineEdit::Normal, groupNames[gid]).trimmed();
    if (!name.isEmpty()) {
        groupNames[gid] = name;
        rebuildGrid();
    }
}

void MainWindow::switchSpace(int gid) {
    for (int i : selectedIndices) mediaSlots[i]->toggleMediaControls(false);
    selectedIndices.clear();
    hoveredIndex = -1;
    openGroupId = gid;
    rebuildGrid();
    setFocus();
}

void MainWindow::openGroup(int gid) { switchSpace(gid); }
void MainWindow::leaveGroup() { switchSpace(0); }

void MainWindow::pruneGroups() {
    for (auto it = groupNames.begin(); it != groupNames.end();) {
        int gid = it->first;
        if (!memberUids(gid).empty()) { ++it; continue; }
        if (openGroupId == gid) openGroupId = 0;
        auto widget = groupTiles.find(gid);
        if (widget != groupTiles.end()) {
            widget->second->hide();
            widget->second->deleteLater();
            groupTiles.erase(widget);
        }
        it = groupNames.erase(it);
    }
}

void MainWindow::updateGroupUi() {
    actionBack->setVisible(openGroupId != 0);
    actionGroup->setVisible(!openGroupId && fullscreenIndex == -1);
    actionGroup->setEnabled(!selectedIndices.empty());
    setWindowTitle(openGroupId ? baseTitle + " - " + groupNames[openGroupId] : baseTitle);
}

GroupTile *MainWindow::groupTileWidget(int gid) {
    auto &tile = groupTiles[gid];
    if (!tile) {
        tile = new GroupTile(container);
        tile->setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Expanding);
        tile->setFocusPolicy(Qt::NoFocus);
        tile->installEventFilter(this);
    }
    tile->setText(QString("%1\n(%2)").arg(groupNames[gid]).arg(int(memberUids(gid).size())));
    return tile;
}

QRect MainWindow::tileRect(const Tile &t) const {
    if (t.isGroup) return groupTiles.at(t.id)->geometry();
    return mediaSlots[indexOfUid(t.id)]->wrapper->geometry();
}

void MainWindow::startDrag(const Tile &t) {
    dragTile = t;
    dragActive = true;
    holdTimer->stop();
    QWidget *source = t.isGroup ? groupTiles.at(t.id) : mediaSlots[indexOfUid(t.id)]->wrapper;
    QPixmap preview;
    if (!t.isGroup) {
        auto &slot = mediaSlots[indexOfUid(t.id)];
        if (slot->type() == MediaType::Video) {
            auto *video = static_cast<VideoSlot*>(slot.get())->video;
            preview = QPixmap::fromImage(video->videoSink()->videoFrame().toImage());
        }
    }
    if (preview.isNull()) preview = source->grab();
    dragPreview->setPixmap(preview.scaled(144, 96, Qt::KeepAspectRatio, Qt::SmoothTransformation));
    dragPreview->adjustSize();
    dragPreview->move(QCursor::pos() + QPoint(12, 14));
    dragPreview->show();
    container->grabMouse(Qt::ClosedHandCursor);
}

void MainWindow::dragOver(const QPoint &p) {
    dragPreview->move(container->mapToGlobal(p) + QPoint(12, 14));
    insertion = -1;
    if (container->rect().contains(p)) {
        for (int i = 0; i < int(tiles.size()); ++i) {
            Tile t = tiles[i];
            QRect r = tileRect(t);
            int gap = grid->spacing() / 2;
            bool pastLast = i + 1 == int(tiles.size()) &&
                (p.y() > r.bottom() || (p.y() >= r.top() && p.x() > r.right()));
            if (!pastLast && !r.adjusted(-gap, -gap, gap, gap).contains(p)) continue;
            bool same = t.isGroup == dragTile.isGroup && t.id == dragTile.id;
            bool center = !openGroupId && !dragTile.isGroup && !same &&
                r.adjusted(r.width()/4, r.height()/4, -r.width()/4, -r.height()/4).contains(p);
            if (!center) endHover();
            else if (!hoverIntent || t.id != hoverTile.id || t.isGroup != hoverTile.isGroup) {
                endHover();
                hoverTile = t;
                hoverIntent = true;
                hoverTimer->start();
            }
            if (groupTargetValid) {
                QString label = t.isGroup ? "Add to group" : "Create group";
                if (dropMarker->text() != label) {
                    dropMarker->setStyleSheet("color: white; background: rgba(0, 90, 160, 95); border: 3px solid #00aaff;");
                    dropMarker->setText(label);
                }
            } else {
                bool after = pastLast || p.x() > r.center().x();
                insertion = i + (after ? 1 : 0);
                r = QRect(after ? r.right() - 2 : r.left(), r.top(), 3, r.height());
                if (!dropMarker->text().isEmpty() || dropMarker->styleSheet().isEmpty()) {
                    dropMarker->setStyleSheet("background: #00aaff;");
                    dropMarker->clear();
                }
            }
            dropMarker->setGeometry(QRect(container->mapToGlobal(r.topLeft()), r.size()));
            if (!dropMarker->isVisible()) {
                dropMarker->show();
                dragPreview->raise();
            }
            return;
        }
    }
    dropMarker->hide();
    endHover();
}

void MainWindow::finishDrop(const QPoint &p) {
    dragOver(p);
    if (groupTargetValid) makeGroup(dragTile.id, groupTarget);
    else if (insertion >= 0) reorderDragged(dragTile, insertion);
}

void MainWindow::endHover() {
    hoverTimer->stop();
    hoverIntent = false;
    groupTargetValid = false;
}

void MainWindow::endDrag() {
    holdTimer->stop();
    endHover();
    if (dragActive) {
        dragPreview->hide();
        dropMarker->hide();
        if (QWidget::mouseGrabber() == container) container->releaseMouse();
    }
    armed = false;
    dragActive = false;
}

void MainWindow::rebuildGrid() {
    endDrag();
    pruneGroups();
    selectedIndices.erase(std::remove_if(selectedIndices.begin(), selectedIndices.end(), [this](int i) {
        if (mediaSlots[i]->group == openGroupId) return false;
        mediaSlots[i]->toggleMediaControls(false);
        return true;
    }), selectedIndices.end());
    for (auto &s : mediaSlots) {
        grid->removeWidget(s->wrapper);
        if (s->group != openGroupId) {
            s->wrapper->hide();
            if (s->type() == MediaType::Video)
                static_cast<VideoSlot*>(s.get())->subtitleOverlay->hide();
        }
    }
    for (auto &entry : groupTiles) {
        grid->removeWidget(entry.second);
        entry.second->hide();
    }
    tiles.clear();
    if (!openGroupId) tiles = computeTopTiles();
    else for (int uid : memberUids(openGroupId)) tiles.push_back({false, uid});
    updateGroupUi();
    updatePlaybackButton();

    int n = static_cast<int>(tiles.size());
    for (int r = 0; r < grid->rowCount(); ++r) grid->setRowStretch(r, 0);
    for (int c = 0; c < grid->columnCount(); ++c) grid->setColumnStretch(c, 0);

    if (n == 0) return;

    int cols = static_cast<int>(std::ceil(std::sqrt(n)));
    int rows = static_cast<int>(std::ceil(static_cast<double>(n) / cols));

    for (int i = 0; i < n; ++i) {
        int r = i / cols;
        int c = i % cols;
        Tile t = tiles[i];
        QWidget *widget = t.isGroup ? groupTileWidget(t.id) : mediaSlots[indexOfUid(t.id)]->wrapper;
        grid->addWidget(widget, r, c);
        widget->show();
    }
    for (int r = 0; r < rows; ++r) grid->setRowStretch(r, 1);
    for (int c = 0; c < cols; ++c) grid->setColumnStretch(c, 1);

    QTimer::singleShot(0, container, [this]() {
        for (auto &s : mediaSlots)
            s->border->setGeometry(s->wrapper->rect());
        highlight();
    });
}


void MainWindow::highlight() {
    actionGroup->setEnabled(!selectedIndices.empty());
    updatePlaybackButton();
    for (int i = 0; i < (int)mediaSlots.size(); ++i) {
        if (i == fullscreenIndex) {
            mediaSlots[i]->border->setStyleSheet("border: none;");
            continue;
        }
        bool selected = std::find(selectedIndices.begin(), selectedIndices.end(), i) != selectedIndices.end();
        bool hovered  = (i == hoveredIndex);

        if (selected)
            mediaSlots[i]->border->setStyleSheet("border: 3px solid #00aaff;");
        else if (hovered)
            mediaSlots[i]->border->setStyleSheet("border: 3px solid #555555;");
        else
            mediaSlots[i]->border->setStyleSheet("border: none;");
    }
}



void MainWindow::removeMedia(int index) {
    if (index < 0 || index >= static_cast<int>(mediaSlots.size())) return;
    if (fullscreenIndex != -1) exitFullscreen();

    auto* w = mediaSlots[index]->wrapper;
    grid->removeWidget(w);
    w->hide();
    mediaSlots.erase(mediaSlots.begin() + index);
    w->deleteLater();

    selectedIndices.erase(
        std::remove_if(selectedIndices.begin(), selectedIndices.end(),
                       [index](int i) { return i == index; }),
        selectedIndices.end()
        );
    for (int &i : selectedIndices)
        if (i > index) --i;

    if (hoveredIndex == index) hoveredIndex = -1;
    else if (hoveredIndex > index) --hoveredIndex;

    if (fullscreenIndex > index) --fullscreenIndex;

    if (volSlider->isVisible()) volSlider->setVisible(false);
    container->update();
    rebuildGrid();
}
