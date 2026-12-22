#ifndef MAINWINDOW_H
#define MAINWINDOW_H

#include <QMainWindow>
#include <vector>
#include <memory>
#include <map>

QT_BEGIN_NAMESPACE
namespace Ui { class MainWindow; }

class QSlider;
class QLabel;
class QGridLayout;
QT_END_NAMESPACE


struct MediaSlot;
class GroupTile;


class MainWindow : public QMainWindow
{
    Q_OBJECT
public:
    explicit MainWindow(QWidget *parent = nullptr);
    ~MainWindow();
    void openCommandLineArgs(const QString &path);

    // One thing in the grid: a slot (id = MediaSlot::uid) or a group (id = group id).
    struct Tile { bool isGroup; int id; };

protected:
    bool eventFilter(QObject *obj, QEvent *event) override;

private slots:
    void play();
    void pause();
    void replay();
    void changeVolume(int value);

private:
    void addMedia(const QString &path);
    void openFiles();
    void openLinks();
    void rebuildGrid();
    void highlight();
    void updatePlaybackButton();
    void removeMedia(int index);
    void enterFullscreen(int index);
    void exitFullscreen();
    void toggleSettings();

    // ---- groups ("subspaces") and slot dragging ----
    void registerSlot(std::unique_ptr<MediaSlot> s);
    int  indexOfUid(int uid) const;
    std::vector<Tile> computeTopTiles() const;          // loose slots + one tile per group, in vector order
    std::vector<int>  memberUids(int gid) const;        // slots of a group, in vector order
    void applyOrder(const std::vector<Tile> &top, int overrideGid, const std::vector<int> &overrideMembers);
    void reorderDragged(const Tile &dragged, int insertion);
    void createGroup();
    void makeGroup(int slotUid, const Tile &target);
    void dissolveGroup(int gid);
    void closeGroupMembers(int gid);
    void moveOutOfGroup(int index);
    void renameGroup(int gid);
    void openGroup(int gid);
    void leaveGroup();
    void switchSpace(int gid);
    void updateGroupUi();
    void pruneGroups();
    GroupTile *groupTileWidget(int gid);
    QRect tileRect(const Tile &t) const;

    bool isControlWidget(QObject *o) const;
    void startDrag(const Tile &t);
    void dragOver(const QPoint &p);
    void finishDrop(const QPoint &p);
    void endHover();
    void endDrag();


    Ui::MainWindow  *ui;
    QWidget         *container;
    QGridLayout     *grid;
    QSlider         *volSlider;
    QAction         *action;
    QWidget         *settings;
    QAction         *actionSettings;
    QTimer          *rebuildDebounce;
    QStringList     pendingPaths;

    //selection related global vars(TODO get rid of ts </3)
    int hoveredIndex = -1;
    int fullscreenIndex = -1;
    bool justClicked = false;

    std::vector<int> selectedIndices{};


    std::vector<std::unique_ptr<MediaSlot>> mediaSlots;

    // groups: a slot's `group` says where it lives; the vector order is the display order
    int nextUid = 1;
    int nextGroupId = 1;
    int openGroupId = 0;                         // 0 = top level, else the group being shown
    std::map<int, QString>    groupNames;
    std::map<int, GroupTile*> groupTiles;
    std::vector<Tile>         tiles;             // what the grid shows right now
    QAction *actionBack = nullptr;
    QAction *actionGroup = nullptr;
    QString  baseTitle;

    // dragging
    bool  armed = false;                         // left button is down on a tile, may turn into a drag
    Tile  armedTile{false, 0};
    QPoint armedPos;
    bool  dragActive = false;
    Tile  dragTile{false, 0};
    QTimer *hoverTimer = nullptr;
    QTimer *holdTimer = nullptr;
    QLabel *dragPreview = nullptr;
    QLabel *dropMarker = nullptr;
    int insertion = -1;
    QString hoverKey;
    Tile  hoverTile{false, 0};
    bool  hoverIntent = false;                   // hovering the middle of a tile = "group with it"
    bool  groupTargetValid = false;
    Tile  groupTarget{false, 0};
};

#endif
